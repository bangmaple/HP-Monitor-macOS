// cmhelper.c - CoreMonitor privileged helper (LaunchDaemon local.hp.coremonitor.helper, runs as root).
//
// Security model (see README "Security"):
//  * XPC Mach service in the system domain; only launchd (root plist) can register that name.
//  * Every incoming connection gets xpc_connection_set_peer_code_signing_requirement() with the requirement string
//    from /Library/Application Support/CoreMonitor/client-requirement (root-owned, written by install.sh from the
//    installed app's cdhash). No file / unreadable / empty -> every connection is refused.
//  * Fixed command allow-list; every value is an integer checked against a fixed range. No shell, no paths, no
//    arbitrary sysctl names from the client: the sysctl names below are compile-time constants. The only program
//    executed is /usr/bin/pmset with a fixed argv (lowpowermode 0|1 on -a/-b/-c).
//  * Never reads or writes debug.arlhwp.* (kernel panic on this machine); sysctl_* refuse that prefix as well.
//  * Low Power Mode is changed ONLY by an explicit set_lpm request from the app. Never on a power-source change.
//
// Build: clang -O2 cmhelper.c -framework CoreFoundation -framework IOKit (see build.sh).
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <IOKit/IOMessage.h>
#include <xpc/xpc.h>
#include <dispatch/dispatch.h>
#include <sys/sysctl.h>
#include <sys/stat.h>
#include <spawn.h>
#include <sys/wait.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <time.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>

#define HELPER_VERSION   "1.1.2"
#define SERVICE_NAME     "local.hp.coremonitor.helper"
#ifndef DIR_SUPPORT        // tests/helper_test.c points these three at a temporary folder
#define DIR_SUPPORT      "/Library/Application Support/CoreMonitor"
#define DIR_LOG          "/Library/Logs/CoreMonitor"
#define FILE_STATE       "/var/run/coremonitor-helper.state"
#endif
#define FILE_REQ         DIR_SUPPORT "/client-requirement"
#define FILE_PROFILES    DIR_SUPPORT "/profiles.plist"
#define FILE_OWNER       DIR_SUPPORT "/owns-cpu-gpu"
#define FILE_LOG         DIR_LOG "/helper.log"
#define TUNE_PIDFILE     "/var/run/hp-power-switch.pid"
// 1.1.1 kill switch: this file exists -> 1.1.0 behaviour (apply at once on a power-source change, no floor hold)
#define FILE_LEGACY      DIR_SUPPORT "/no-debounce"
#define DEBOUNCE_SEC     2    // power-source change -> apply after the source has been stable this long
#define LOWER_HOLD_SEC   10   // after that, a LOWER GT floor waits this much longer (SLPC request outside the unplug transient)

// ---------------------------------------------------------------- logging
static void logf_(const char *fmt, ...) {
    struct stat st;
    if (stat(FILE_LOG, &st) == 0 && st.st_size > 512 * 1024) rename(FILE_LOG, FILE_LOG ".1");
    FILE *f = fopen(FILE_LOG, "a");
    if (!f) return;
    char ts[32]; time_t t = time(NULL); struct tm tm; localtime_r(&t, &tm);
    strftime(ts, sizeof ts, "%F %T", &tm);
    fprintf(f, "[%s] ", ts);
    va_list ap; va_start(ap, fmt); vfprintf(f, fmt, ap); va_end(ap);
    fputc('\n', f);
    fclose(f);
}

// ---------------------------------------------------------------- sysctl (exact names only)
static int name_ok(const char *n) { return n && strncmp(n, "debug.arlhwp", 12) != 0; }
static int sc_exists(const char *n) {
    if (!name_ok(n)) return 0;
    size_t len = 0;
    return sysctlbyname(n, NULL, &len, NULL, 0) == 0;
}
static int sc_get_int(const char *n, int *out) {
    if (!name_ok(n)) return -1;
    int v = 0; size_t len = sizeof v;
    if (sysctlbyname(n, &v, &len, NULL, 0) != 0 || len != sizeof v) return -1;
    *out = v; return 0;
}
static int sc_set_int(const char *n, int v) {
    if (!name_ok(n)) return EPERM;
    if (sysctlbyname(n, NULL, NULL, &v, sizeof v) != 0) return errno ? errno : EIO;
    return 0;
}
static int sc_get_str(const char *n, char *buf, size_t cap) {
    if (!name_ok(n) || cap < 2) return -1;
    size_t len = cap - 1;
    if (sysctlbyname(n, buf, &len, NULL, 0) != 0) return -1;
    buf[len < cap ? len : cap - 1] = 0;
    return 0;
}

// ---------------------------------------------------------------- profile model
typedef struct {
    int epp;        // -1 = leave XCPM/CPUFriend, 0..255
    int pl1, pl2;   // 5..1024 W (MSR 0x610 + MMIO 0x59A0 kept in sync)
    int pl3;        // -1 untouched, 0 disable, 40..200 W
    int pl4;        // -1 untouched, 40..127 W (AC only; on battery ignored, dc_pl4 owns PL4)
    int turbo;      // 1 = HWP max = highest on every core (debug.hphwp.max_floor=1), 0 = XCPM per-core caps
    int gpu_min;    // 0 = leave, else MHz (clamped to RPn..max at apply time)
    int bdprochot;  // 1 = enabled (default), 0 = disabled (explicit opt-in)
    char preset[24];
} profile_t;

static const profile_t kMaxPerf = { 0, 1024, 1024, -1, -1, 1, 1800, 1, "max" };

typedef struct {
    profile_t ac, dc;
    int control;     // 1 = helper owns the CPU/GPU knobs (tune daemon defers), 0 = hand back
    int autoclamp;   // 1 = clear the GPU 100 MHz clamp automatically when detected
} config_t;

static config_t gCfg;
static int gSourceAC = -1;          // 1 AC, 0 battery, -1 unknown
static char gLastApply[2048] = "";
static time_t gLastClampClear = 0;
static int gClampStreak = 0;
static int gClampClears = 0;
static int gBdWroteZero = 0;   // we requested BD PROCHOT off
static int gBdTripLatched = 0; // kernel guard re-enabled it (>= bd_templimit): do not disable again until the user re-applies
static unsigned gPsGen = 0;    // 1.1.1: bumped by every power-source change; a newer change cancels the older debounce
static int gPsPending = 0;     // 1.1.1: debounce running: periodic() leaves the knobs alone
static int gRaised = 0;        // 1.1.2: raise_limits ran in this debounce, so the full profile is still owed
static time_t gLowerHoldUntil = 0; // 1.1.1: monotonic s; until then gpu_set_min refuses to LOWER the floor
static time_t mono(void) { return (time_t)(clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000000ULL); }
static int legacy(void) { struct stat st; return stat(FILE_LEGACY, &st) == 0; }

static int in_range(int v, int lo, int hi) { return v >= lo && v <= hi; }
static int preset_ok(const char *p) {
    static const char *ok[] = { "max", "balanced", "saver", "custom" };
    for (size_t i = 0; i < sizeof ok / sizeof *ok; i++) if (!strcmp(p, ok[i])) return 1;
    return 0;
}
static int profile_valid(const profile_t *p) {
    return in_range(p->epp, -1, 255) && in_range(p->pl1, 5, 1024) && in_range(p->pl2, 5, 1024) &&
           (p->pl3 == -1 || p->pl3 == 0 || in_range(p->pl3, 40, 200)) &&
           (p->pl4 == -1 || in_range(p->pl4, 40, 127)) && in_range(p->turbo, 0, 1) &&
           (p->gpu_min == 0 || in_range(p->gpu_min, 100, 3000)) && in_range(p->bdprochot, 0, 1) && preset_ok(p->preset);
}

// ---- persistence (CFPropertyList, root-owned 0644)
static void dict_set_int(CFMutableDictionaryRef d, const char *k, int v) {
    CFStringRef ks = CFStringCreateWithCString(NULL, k, kCFStringEncodingUTF8);
    CFNumberRef n = CFNumberCreate(NULL, kCFNumberIntType, &v);
    CFDictionarySetValue(d, ks, n); CFRelease(ks); CFRelease(n);
}
static int dict_get_int(CFDictionaryRef d, const char *k, int dflt) {
    if (!d) return dflt;
    CFStringRef ks = CFStringCreateWithCString(NULL, k, kCFStringEncodingUTF8);
    CFTypeRef v = CFDictionaryGetValue(d, ks); CFRelease(ks);
    int r = dflt;
    if (v && CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue(v, kCFNumberIntType, &r);
    return r;
}
static CFMutableDictionaryRef profile_to_cf(const profile_t *p) {
    CFMutableDictionaryRef d = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    dict_set_int(d, "epp", p->epp); dict_set_int(d, "pl1", p->pl1); dict_set_int(d, "pl2", p->pl2);
    dict_set_int(d, "pl3", p->pl3); dict_set_int(d, "pl4", p->pl4); dict_set_int(d, "turbo", p->turbo);
    dict_set_int(d, "gpu_min", p->gpu_min); dict_set_int(d, "bdprochot", p->bdprochot);
    CFStringRef ps = CFStringCreateWithCString(NULL, p->preset, kCFStringEncodingUTF8);
    CFDictionarySetValue(d, CFSTR("preset"), ps); CFRelease(ps);
    return d;
}
static profile_t profile_from_cf(CFDictionaryRef d) {
    profile_t p = kMaxPerf;
    if (!d || CFGetTypeID(d) != CFDictionaryGetTypeID()) return p;
    p.epp = dict_get_int(d, "epp", p.epp); p.pl1 = dict_get_int(d, "pl1", p.pl1); p.pl2 = dict_get_int(d, "pl2", p.pl2);
    p.pl3 = dict_get_int(d, "pl3", p.pl3); p.pl4 = dict_get_int(d, "pl4", p.pl4); p.turbo = dict_get_int(d, "turbo", p.turbo);
    p.gpu_min = dict_get_int(d, "gpu_min", p.gpu_min); p.bdprochot = dict_get_int(d, "bdprochot", p.bdprochot);
    CFTypeRef ps = CFDictionaryGetValue(d, CFSTR("preset"));
    if (ps && CFGetTypeID(ps) == CFStringGetTypeID()) CFStringGetCString(ps, p.preset, sizeof p.preset, kCFStringEncodingUTF8);
    if (!profile_valid(&p)) { logf_("stored profile invalid -> Max Performance"); p = kMaxPerf; }
    return p;
}
static void config_defaults(void) {
    gCfg.ac = kMaxPerf; gCfg.dc = kMaxPerf; gCfg.control = 1; gCfg.autoclamp = 1;
}
static void config_load(void) {
    config_defaults();
    CFURLRef u = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)FILE_PROFILES, strlen(FILE_PROFILES), false);
    CFReadStreamRef rs = CFReadStreamCreateWithFile(NULL, u); CFRelease(u);
    if (!rs || !CFReadStreamOpen(rs)) { if (rs) CFRelease(rs); logf_("no profiles.plist: defaults (AC = DC = Max Performance)"); return; }
    CFPropertyListRef pl = CFPropertyListCreateWithStream(NULL, rs, 0, kCFPropertyListImmutable, NULL, NULL);
    CFReadStreamClose(rs); CFRelease(rs);
    if (!pl || CFGetTypeID(pl) != CFDictionaryGetTypeID()) { if (pl) CFRelease(pl); return; }
    gCfg.ac = profile_from_cf(CFDictionaryGetValue(pl, CFSTR("ac")));
    gCfg.dc = profile_from_cf(CFDictionaryGetValue(pl, CFSTR("dc")));
    gCfg.control = dict_get_int(pl, "control", 1) ? 1 : 0;
    gCfg.autoclamp = dict_get_int(pl, "autoclamp", 1) ? 1 : 0;
    CFRelease(pl);
}
static void config_save(void) {
    CFMutableDictionaryRef d = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFMutableDictionaryRef a = profile_to_cf(&gCfg.ac), b = profile_to_cf(&gCfg.dc);
    CFDictionarySetValue(d, CFSTR("ac"), a); CFDictionarySetValue(d, CFSTR("dc"), b); CFRelease(a); CFRelease(b);
    dict_set_int(d, "control", gCfg.control); dict_set_int(d, "autoclamp", gCfg.autoclamp);
    CFDataRef data = CFPropertyListCreateData(NULL, d, kCFPropertyListXMLFormat_v1_0, 0, NULL);
    CFRelease(d);
    if (!data) return;
    const char *tmp = FILE_PROFILES ".tmp";
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0644);
    if (fd >= 0) {
        ssize_t n = write(fd, CFDataGetBytePtr(data), (size_t)CFDataGetLength(data));
        fchmod(fd, 0644); close(fd);
        if (n == CFDataGetLength(data)) rename(tmp, FILE_PROFILES); else unlink(tmp);
    }
    CFRelease(data);
}

// ---------------------------------------------------------------- owner flag / tune daemon hand-over
static void tune_hup(void) {
    FILE *f = fopen(TUNE_PIDFILE, "r");
    if (!f) return;
    int pid = 0;
    if (fscanf(f, "%d", &pid) == 1 && pid > 1) {
        if (kill(pid, 0) == 0) { kill(pid, SIGHUP); logf_("sent SIGHUP to xegfx-hp-tune (pid %d)", pid); }
    }
    fclose(f);
}
static void owner_flag(int on) {
    if (on) {
        int fd = open(FILE_OWNER, O_WRONLY | O_CREAT | O_NOFOLLOW, 0644);
        if (fd >= 0) { (void)write(fd, "coremonitor\n", 12); close(fd); }
    } else {
        unlink(FILE_OWNER);
    }
}

// ---------------------------------------------------------------- GPU
typedef struct { int ok, slpc, act, req, min, max, rp0, rp1, rpn, boost; } gt_t;
static gt_t gt_read(void) {
    gt_t g; memset(&g, 0, sizeof g);
    char b[256];
    if (sc_get_str("debug.xegfx_gt", b, sizeof b) != 0) return g;
    if (sscanf(b, "slpc %d act %d req %d min %d max %d rp0 %d rp1 %d rpn %d boost %d",
               &g.slpc, &g.act, &g.req, &g.min, &g.max, &g.rp0, &g.rp1, &g.rpn, &g.boost) == 9) g.ok = 1;
    return g;
}
// race-free GT floor write (same sequence as xegfx-hp-tune.sh set_floor): block XeGfxAccel burst boost, wait until no
// boost is in flight (it would restore its saved floor afterwards), write the floor, boost target = floor.
static int gpu_set_min(int want, char *note, size_t cap) {
    gt_t g = gt_read();
    if (!g.ok) { snprintf(note, cap, "gpu: XeGfx not loaded"); return ENODEV; }
    int hi = g.max > 0 ? g.max : g.rp0, lo = g.rpn > 0 ? g.rpn : 100;
    if (want > hi) want = hi;
    if (want < lo) want = lo;
    int cur = 0;
    if (sc_get_int("debug.xegfx_gt_min", &cur) == 0 && cur == want) { snprintf(note, cap, "gpu_min=%d (ok)", want); return 0; }
    if (want < cur && mono() < gLowerHoldUntil) { snprintf(note, cap, "gpu_min %d->%d deferred", cur, want); return EAGAIN; }
    int haveBoost = sc_exists("debug.xegfxaccel_iop_xe_boost_us");
    if (haveBoost) {
        int bu = 0;
        if (sc_get_int("debug.xegfxaccel_iop_xe_boost_us", &bu) != 0 || bu != 0) sc_set_int("debug.xegfxaccel_iop_xe_boost_us", 0);
        for (int i = 0; i < 40; i++) {
            int fl = 0;
            if (sc_get_int("debug.xegfxaccel_iop_xe_boost_floor", &fl) != 0 || fl == 0) break;
            usleep(50000);
        }
    }
    int rc = sc_set_int("debug.xegfx_gt_min", want);
    int bm = 0;
    if (haveBoost && rc == 0 && (sc_get_int("debug.xegfxaccel_iop_xe_boost_mhz", &bm) != 0 || bm != want))
        sc_set_int("debug.xegfxaccel_iop_xe_boost_mhz", want);
    int now = 0; sc_get_int("debug.xegfx_gt_min", &now);
    snprintf(note, cap, "gpu_min %d->%d rc=%d", cur, now, rc);
    return rc;
}
// HPECWake replay 2 (TM06 / GSWS SW-SMI) then 3 (EC0._Q06 = what an AC replug runs): clears the 100 MHz GPU clamp
static int gpu_clear_clamp(char *note, size_t cap) {
    if (!sc_exists("debug.hpecwake.replay")) { snprintf(note, cap, "clamp: HPECWake not loaded"); return ENODEV; }
    time_t now = time(NULL);
    if (now - gLastClampClear < 10) { snprintf(note, cap, "clamp: rate limited"); return EBUSY; }
    gLastClampClear = now;
    int r2 = sc_set_int("debug.hpecwake.replay", 2);
    sleep(1);
    int r3 = sc_set_int("debug.hpecwake.replay", 3);
    gClampClears++;
    snprintf(note, cap, "clamp clear: replay2 rc=%d replay3 rc=%d", r2, r3);
    logf_("%s", note);
    return r2 ? r2 : r3;
}
static int gt_clamped(const gt_t *g) {   // act stuck at ~100 MHz while a floor >= 800 MHz is set (GT awake: act > 0)
    return g->ok && g->act > 0 && g->act <= 200 && g->min >= 800;
}

// ---------------------------------------------------------------- apply
static int hphwp_version(void) { int v = 0; return sc_get_int("debug.hphwp.version", &v) == 0 ? v : 0; }

static void ap(char *buf, size_t cap, const char *fmt, ...) {
    size_t n = strlen(buf);
    if (n + 1 >= cap) return;
    va_list a; va_start(a, fmt); vsnprintf(buf + n, cap - n, fmt, a); va_end(a);
}
// writes the kernel refused (EIO = did not stick, e.g. MSR 0x610 PL2 on this CPU; EPERM = locked) are not retried
// for the same value by the 15 s reassert; set_profile / apply_now / wake clear this memo
static struct { const char *name; int val; } gFailed[16];
static void failed_clear(void) { memset(gFailed, 0, sizeof gFailed); }
static int failed_has(const char *n, int v) {
    for (int i = 0; i < 16; i++) if (gFailed[i].name == n && gFailed[i].val == v) return 1;
    return 0;
}
static void failed_add(const char *n, int v) {
    for (int i = 0; i < 16; i++) if (!gFailed[i].name || gFailed[i].name == n) { gFailed[i].name = n; gFailed[i].val = v; return; }
}
static const char *const kPL[4] = { "debug.hphwp.mmio_pl1", "debug.hphwp.msr_pl1", "debug.hphwp.mmio_pl2", "debug.hphwp.msr_pl2" };
static void set_if(const char *name, int want, char *out, size_t cap) {
    int cur = 0;
    if (sc_get_int(name, &cur) != 0) { ap(out, cap, " %s=n/a", name + 12); return; }
    if (cur == want) return;
    if (failed_has(name, want)) { ap(out, cap, " %s=%d(not writable)", name + 12, cur); return; }
    int rc = sc_set_int(name, want);
    if (rc == EIO || rc == EPERM) failed_add(name, want);
    ap(out, cap, " %s %d->%d%s", name + 12, cur, want, rc ? (rc == EBUSY ? "(busy)" : rc == EPERM ? "(locked/refused)" : "(err)") : "");
}

static void apply_profile(const char *why) {
    if (!gCfg.control) return;
    const profile_t *p = gSourceAC == 0 ? &gCfg.dc : &gCfg.ac;
    char out[sizeof gLastApply] = "";
    ap(out, sizeof out, "%s src=%s preset=%s:", why, gSourceAC == 0 ? "battery" : "ac", p->preset);
    int v = hphwp_version();
    if (v >= 112) {
        set_if("debug.hphwp.epp_override", p->epp, out, sizeof out);
        set_if("debug.hphwp.max_floor", p->turbo, out, sizeof out);
    } else {
        ap(out, sizeof out, " hwpfix<1.1.2: CPU knobs skipped");
    }
    if (v >= 117) {
        // PL1/PL2: MSR 0x610 and MMIO 0x59A0 together (the CPU uses the lower). MSR PL2 writes are ignored by this
        // CPU's firmware (msr_pl2 err=4); MMIO PL2 is the effective one.
        set_if(kPL[0], p->pl1, out, sizeof out);
        set_if(kPL[1], p->pl1, out, sizeof out);
        set_if(kPL[2], p->pl2, out, sizeof out);
        set_if(kPL[3], p->pl2, out, sizeof out);
    }
    if (v >= 120) {
        if (p->pl3 != -1) set_if("debug.hphwp.pl3", p->pl3, out, sizeof out);
        if (p->pl4 != -1 && gSourceAC != 0) set_if("debug.hphwp.pl4", p->pl4, out, sizeof out);
        int bd = 1;
        if (sc_get_int("debug.hphwp.bdprochot", &bd) == 0 && bd == 1 && gBdWroteZero && p->bdprochot == 0 && !gBdTripLatched) {
            gBdTripLatched = 1;
            logf_("BD PROCHOT was re-enabled by the kernel temperature guard: stays enabled until the profile is re-applied");
        }
        if (p->bdprochot == 1 || !gBdTripLatched) {
            set_if("debug.hphwp.bdprochot", p->bdprochot, out, sizeof out);
            if (sc_get_int("debug.hphwp.bdprochot", &bd) == 0) gBdWroteZero = (bd == 0);
        } else {
            ap(out, sizeof out, " bdprochot=1(guard tripped)");
        }
    } else if (p->pl3 != -1 || p->pl4 != -1 || p->bdprochot == 0) {
        ap(out, sizeof out, " (PL3/PL4/BD PROCHOT need ThinkBookHWPFix 1.2.0)");
    }
    if (p->gpu_min > 0) {
        char n[128] = ""; gpu_set_min(p->gpu_min, n, sizeof n);
        ap(out, sizeof out, " %s", n);
    }
    if (strcmp(out, gLastApply) != 0) {
        snprintf(gLastApply, sizeof gLastApply, "%s", out);
        logf_("%s", out);
    }
}

// 1.1.2: a charger was plugged in: raise PL1/PL2 to the AC profile without waiting for the debounce. Only those four, and
// only upwards. Everything else (GT floor, turbo, PL4, BD PROCHOT and its guard latch) is left to apply_profile after the
// delay. A refused write is not remembered: apply_profile tries it again.
static void raise_limits(void) {
    if (!gCfg.control || hphwp_version() < 117) return;
    const int want[4] = { gCfg.ac.pl1, gCfg.ac.pl1, gCfg.ac.pl2, gCfg.ac.pl2 };
    char out[256] = "";
    for (int i = 0; i < 4; i++) {
        int cur = 0;
        if (sc_get_int(kPL[i], &cur) != 0 || want[i] <= cur || failed_has(kPL[i], want[i])) continue;
        int rc = sc_set_int(kPL[i], want[i]);
        ap(out, sizeof out, " %s %d->%d%s", kPL[i] + 12, cur, want[i], rc ? "(refused, retried after the delay)" : "");
    }
    if (out[0]) logf_("plugged in, limits raised at once:%s", out);
}

static void write_state(void) {
    static char last[sizeof gLastApply + 256] = "";
    char now[sizeof last];
    snprintf(now, sizeof now, "version=%s\ncontrol=%d\nautoclamp=%d\nsource=%s\nclamp_clears=%d\nlast=%s\n", HELPER_VERSION, gCfg.control,
             gCfg.autoclamp, gSourceAC == 1 ? "ac" : gSourceAC == 0 ? "battery" : "?", gClampClears, gLastApply);
    if (!strcmp(now, last) && access(FILE_STATE, F_OK) == 0) return;   // 1.1.2: was rewritten every 15 s
    FILE *f = fopen(FILE_STATE ".tmp", "w");
    if (!f) return;
    fputs(now, f);
    fchmod(fileno(f), 0644);
    if (fclose(f) == 0 && rename(FILE_STATE ".tmp", FILE_STATE) == 0) snprintf(last, sizeof last, "%s", now);
}

// ---------------------------------------------------------------- power source / wake / periodic
static int source_read(void) {   // 1 AC, 0 battery, -1 not known
    CFTypeRef info = IOPSCopyPowerSourcesInfo();
    if (!info) return -1;
    CFStringRef t = IOPSGetProvidingPowerSourceType(info);
    int s = !t ? -1 : CFEqual(t, CFSTR(kIOPMACPowerKey)) ? 1 : CFEqual(t, CFSTR(kIOPMBatteryPowerKey)) ? 0 : -1;
    CFRelease(info);
    return s;
}
static int source_is_ac(void) { return source_read() != 0; }
static void ps_changed(void *ctx) {
    (void)ctx;
    int src = source_read(), ac = src != 0;
    if (legacy()) {   // 1.1.0
        if (ac == gSourceAC) return;
        gSourceAC = ac;
        apply_profile(ac ? "power=AC" : "power=battery");   // NOTE: never touches Low Power Mode
        write_state();
        return;
    }
    // 1.1.1: the unplug instant is busy (firmware _Q06 -> SW-SMI, powerd, battery polls, display): apply only after the
    // source has been stable DEBOUNCE_SEC, and lower the GT floor LOWER_HOLD_SEC after that.
    // 1.1.2: that is an unplug problem. On a plug-in the battery's PL1/PL2 are raised here, before the delay.
    if (ac == gSourceAC && !gPsPending) return;   // battery-percent updates etc.
    unsigned gen = ++gPsGen;
    gPsPending = 1;
    gLowerHoldUntil = mono() + DEBOUNCE_SEC + LOWER_HOLD_SEC;
    if (src == 1 && gSourceAC != 1) { gSourceAC = 1; gRaised = 1; raise_limits(); }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, DEBOUNCE_SEC * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (gen != gPsGen) return;
        gPsPending = 0;
        int now = source_is_ac();
        if (now == gSourceAC && !gRaised) return;   // flapped back
        gRaised = 0;
        gSourceAC = now;
        apply_profile(now ? "power=AC" : "power=battery");
        write_state();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (LOWER_HOLD_SEC + 1) * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (gen != gPsGen) return;
            apply_profile("floor hold over");
            write_state();
        });
    });
}

static io_connect_t gRootPort;
static void pm_cb(void *ref, io_service_t svc, natural_t type, void *arg) {
    (void)ref; (void)svc;
    switch (type) {
    case kIOMessageCanSystemSleep:
    case kIOMessageSystemWillSleep:
        IOAllowPowerChange(gRootPort, (long)arg);
        break;
    case kIOMessageSystemHasPoweredOn:
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            gSourceAC = source_is_ac();
            failed_clear();
            apply_profile("wake");
            write_state();
        });
        break;
    default: break;
    }
}

static void periodic(void) {
    if (gPsPending) return;   // 1.1.1: a debounced power-source change applies itself
    int ac = source_is_ac();
    if (ac != gSourceAC) { gSourceAC = ac; apply_profile("power(poll)"); }
    else apply_profile("reassert");        // writes only values that drifted (firmware SMI, wake, other tools)
    if (gCfg.control && gCfg.autoclamp) {
        gt_t g = gt_read();
        gClampStreak = gt_clamped(&g) ? gClampStreak + 1 : 0;
        if (gClampStreak >= 2 && time(NULL) - gLastClampClear > 120) {
            char n[128]; gpu_clear_clamp(n, sizeof n); gClampStreak = 0;
        }
    }
    write_state();
}

// ---------------------------------------------------------------- Low Power Mode (explicit only)
static int run_pmset_lpm(const char *scope, int val) {
    const char *argv[] = { "/usr/bin/pmset", scope, "lowpowermode", val ? "1" : "0", NULL };
    char *envp[] = { "PATH=/usr/bin:/bin:/usr/sbin:/sbin", NULL };
    pid_t pid; int st = 0;
    if (posix_spawn(&pid, argv[0], NULL, NULL, (char *const *)argv, envp) != 0) return EIO;
    if (waitpid(pid, &st, 0) < 0) return EIO;
    return (WIFEXITED(st) && WEXITSTATUS(st) == 0) ? 0 : EIO;
}

// ---------------------------------------------------------------- XPC
static int x_int(xpc_object_t m, const char *k, int *out) {
    xpc_object_t v = xpc_dictionary_get_value(m, k);
    if (!v || xpc_get_type(v) != XPC_TYPE_INT64) return -1;
    int64_t x = xpc_int64_get_value(v);
    if (x < -100000 || x > 100000) return -1;
    *out = (int)x; return 0;
}
static void profile_to_xpc(xpc_object_t d, const char *prefix, const profile_t *p) {
    char k[48];
#define PUT(f) snprintf(k, sizeof k, "%s_" #f, prefix); xpc_dictionary_set_int64(d, k, p->f);
    PUT(epp) PUT(pl1) PUT(pl2) PUT(pl3) PUT(pl4) PUT(turbo) PUT(gpu_min) PUT(bdprochot)
#undef PUT
    snprintf(k, sizeof k, "%s_preset", prefix); xpc_dictionary_set_string(d, k, p->preset);
}
static void fill_config(xpc_object_t r) {
    xpc_dictionary_set_string(r, "version", HELPER_VERSION);
    xpc_dictionary_set_int64(r, "control", gCfg.control);
    xpc_dictionary_set_int64(r, "autoclamp", gCfg.autoclamp);
    xpc_dictionary_set_int64(r, "source_ac", gSourceAC);
    xpc_dictionary_set_int64(r, "hphwp_version", hphwp_version());
    xpc_dictionary_set_int64(r, "clamp_clears", gClampClears);
    xpc_dictionary_set_int64(r, "bd_tripped", gBdTripLatched);
    xpc_dictionary_set_string(r, "last_apply", gLastApply);
    profile_to_xpc(r, "ac", &gCfg.ac);
    profile_to_xpc(r, "dc", &gCfg.dc);
}

static void handle(xpc_connection_t peer, xpc_object_t msg) {
    xpc_object_t reply = xpc_dictionary_create_reply(msg);
    if (!reply) return;
    const char *cmd = xpc_dictionary_get_string(msg, "cmd");
    int rc = 0; char note[256] = "";
    if (!cmd) {
        rc = EINVAL;
    } else if (!strcmp(cmd, "get")) {
        /* config only */
    } else if (!strcmp(cmd, "set_profile")) {
        const char *which = xpc_dictionary_get_string(msg, "which");
        const char *preset = xpc_dictionary_get_string(msg, "preset");
        profile_t p; memset(&p, 0, sizeof p);
        if (!which || (strcmp(which, "ac") && strcmp(which, "dc")) || !preset || strlen(preset) >= sizeof p.preset ||
            x_int(msg, "epp", &p.epp) || x_int(msg, "pl1", &p.pl1) || x_int(msg, "pl2", &p.pl2) ||
            x_int(msg, "pl3", &p.pl3) || x_int(msg, "pl4", &p.pl4) || x_int(msg, "turbo", &p.turbo) ||
            x_int(msg, "gpu_min", &p.gpu_min) || x_int(msg, "bdprochot", &p.bdprochot)) {
            rc = EINVAL;
        } else {
            snprintf(p.preset, sizeof p.preset, "%s", preset);
            if (!profile_valid(&p)) rc = ERANGE;
            else {
                if (!strcmp(which, "ac")) gCfg.ac = p; else gCfg.dc = p;
                config_save();
                logf_("set_profile %s preset=%s epp=%d pl1=%d pl2=%d pl3=%d pl4=%d turbo=%d gpu_min=%d bdprochot=%d", which,
                      p.preset, p.epp, p.pl1, p.pl2, p.pl3, p.pl4, p.turbo, p.gpu_min, p.bdprochot);
                gLastApply[0] = 0; gBdTripLatched = 0; failed_clear(); gLowerHoldUntil = 0;
                apply_profile("set_profile");
            }
        }
    } else if (!strcmp(cmd, "set_control")) {
        int on = 0;
        if (x_int(msg, "on", &on) || !in_range(on, 0, 1)) rc = EINVAL;
        else {
            gCfg.control = on; config_save(); owner_flag(on);
            if (on) { gLastApply[0] = 0; apply_profile("control on"); }
            else {
                if (sc_exists("debug.hphwp.bdprochot")) sc_set_int("debug.hphwp.bdprochot", 1);
                tune_hup();   // xegfx-hp-tune.sh re-applies its own profile
                logf_("control off: BD PROCHOT restored, knobs handed back to xegfx-hp-tune");
            }
        }
    } else if (!strcmp(cmd, "set_autoclamp")) {
        int on = 0;
        if (x_int(msg, "on", &on) || !in_range(on, 0, 1)) rc = EINVAL;
        else { gCfg.autoclamp = on; config_save(); }
    } else if (!strcmp(cmd, "apply_now")) {
        gSourceAC = source_is_ac(); gLastApply[0] = 0; gBdTripLatched = 0; failed_clear(); gLowerHoldUntil = 0;
        apply_profile("apply_now");
    } else if (!strcmp(cmd, "clear_gpu_clamp")) {
        rc = gpu_clear_clamp(note, sizeof note);
    } else if (!strcmp(cmd, "set_lpm")) {
        const char *scope = xpc_dictionary_get_string(msg, "scope");
        int val = 0;
        const char *flag = NULL;
        if (scope && !strcmp(scope, "ac")) flag = "-c";
        else if (scope && !strcmp(scope, "battery")) flag = "-b";
        else if (scope && !strcmp(scope, "all")) flag = "-a";
        if (!flag || x_int(msg, "value", &val) || !in_range(val, 0, 1)) rc = EINVAL;
        else { rc = run_pmset_lpm(flag, val); logf_("user request: pmset %s lowpowermode %d rc=%d", flag, val, rc); }
    } else {
        rc = EINVAL;
    }
    xpc_dictionary_set_int64(reply, "rc", rc);
    if (note[0]) xpc_dictionary_set_string(reply, "note", note);
    fill_config(reply);
    xpc_connection_send_message(peer, reply);
    xpc_release(reply);
    write_state();
}

static char gReq[1024] = "";
static void load_requirement(void) {
    struct stat st;
    gReq[0] = 0;
    if (lstat(FILE_REQ, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != 0 || (st.st_mode & 022)) {
        logf_("client-requirement missing or not root-owned/0644: all clients refused");
        return;
    }
    FILE *f = fopen(FILE_REQ, "r");
    if (!f) return;
    size_t n = fread(gReq, 1, sizeof gReq - 1, f); fclose(f);
    gReq[n] = 0;
    while (n && (gReq[n - 1] == '\n' || gReq[n - 1] == ' ')) gReq[--n] = 0;
}

static void on_term(void) {
    // never leave BD PROCHOT disabled without the helper watching
    int bd = 1;
    if (sc_get_int("debug.hphwp.bdprochot", &bd) == 0 && bd == 0) {
        sc_set_int("debug.hphwp.bdprochot", 1);
        logf_("exit: BD PROCHOT restored to enabled");
    }
    logf_("helper exit");
    unlink(FILE_STATE);
    exit(0);
}

int main(void) {
    mkdir(DIR_SUPPORT, 0755); mkdir(DIR_LOG, 0755);
    umask(022);
    config_load();
    load_requirement();
    logf_("helper %s start: control=%d autoclamp=%d hwpfix=%d req=%s debounce=%s", HELPER_VERSION, gCfg.control,
          gCfg.autoclamp, hphwp_version(), gReq[0] ? "set" : "MISSING", legacy() ? "off (no-debounce file)" : "on");
    owner_flag(gCfg.control);
    if (gCfg.control) tune_hup();

    signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN);
    dispatch_source_t st = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(st, ^{ on_term(); });
    dispatch_resume(st);
    dispatch_source_t si = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(si, ^{ on_term(); });
    dispatch_resume(si);

    // power source change -> apply that source's profile (IOPSNotificationCreateRunLoopSource)
    CFRunLoopSourceRef ps = IOPSNotificationCreateRunLoopSource(ps_changed, NULL);
    if (ps) CFRunLoopAddSource(CFRunLoopGetMain(), ps, kCFRunLoopDefaultMode);
    // wake -> re-apply (firmware _WAK rewrites RAPL/PL4/BD PROCHOT)
    IONotificationPortRef np = NULL; io_object_t nobj;
    gRootPort = IORegisterForSystemPower(NULL, &np, pm_cb, &nobj);
    if (gRootPort) CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(np), kCFRunLoopDefaultMode);

    gSourceAC = source_is_ac();
    // give kexts time to publish their sysctls at boot
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        gLastApply[0] = 0; apply_profile("start"); write_state();
    });
    dispatch_source_t tm = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(tm, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), 15 * NSEC_PER_SEC, 2 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(tm, ^{ periodic(); });
    dispatch_resume(tm);

    xpc_connection_t listener = xpc_connection_create_mach_service(SERVICE_NAME, dispatch_get_main_queue(),
                                                                   XPC_CONNECTION_MACH_SERVICE_LISTENER);
    xpc_connection_set_event_handler(listener, ^(xpc_object_t peer) {
        if (xpc_get_type(peer) != XPC_TYPE_CONNECTION) return;
        if (!gReq[0]) load_requirement();
        if (!gReq[0]) { xpc_connection_cancel(peer); return; }
        if (xpc_connection_set_peer_code_signing_requirement(peer, gReq) != 0) { xpc_connection_cancel(peer); return; }
        xpc_connection_set_target_queue(peer, dispatch_get_main_queue());
        xpc_connection_set_event_handler(peer, ^(xpc_object_t ev) {
            if (xpc_get_type(ev) == XPC_TYPE_DICTIONARY) handle(peer, ev);
            else if (ev == XPC_ERROR_PEER_CODE_SIGNING_REQUIREMENT) logf_("refused a client: code signing requirement not met");
        });
        xpc_connection_resume(peer);
    });
    xpc_connection_resume(listener);
    CFRunLoopRun();
    return 0;
}
