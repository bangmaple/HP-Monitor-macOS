// Power-source tests for the privileged helper. The real cmhelper.c runs against a fake kernel and a fake power source:
// sysctlbyname and the two IOPS calls below replace the system's for this program. No root, no hardware access, no
// helper connection; files go to HPTEST_DIR (a temporary folder). Uses the real 2 s and 10 s delays: takes about 50 s.
#define DIR_SUPPORT HPTEST_DIR
#define DIR_LOG     HPTEST_DIR
#define FILE_STATE  HPTEST_DIR "/state"
#define main helper_main
#include "../src/helper/cmhelper.c"
#undef main

static int fails, checks;
#define CHECK(c, ...) do { checks++; if (!(c)) { fails++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); puts(""); } } while (0)

// ---- fake kernel
typedef struct { const char *n; int v, err, writes; } knob_t;   // err: a write fails with this and changes nothing
enum { VER, EPP, FLOOR, MPL1, SPL1, MPL2, SPL2, PL3, PL4, BD, GTMIN, BUS, BMHZ, BFL, NK };
static knob_t K[NK] = {
    [VER] = {"debug.hphwp.version", 124, 0, 0}, [EPP] = {"debug.hphwp.epp_override", 0, 0, 0},
    [FLOOR] = {"debug.hphwp.max_floor", 0, 0, 0}, [MPL1] = {"debug.hphwp.mmio_pl1", 0, 0, 0},
    [SPL1] = {"debug.hphwp.msr_pl1", 0, 0, 0}, [MPL2] = {"debug.hphwp.mmio_pl2", 0, 0, 0},
    [SPL2] = {"debug.hphwp.msr_pl2", 0, 0, 0}, [PL3] = {"debug.hphwp.pl3", 0, 0, 0}, [PL4] = {"debug.hphwp.pl4", 0, 0, 0},
    [BD] = {"debug.hphwp.bdprochot", 0, 0, 0}, [GTMIN] = {"debug.xegfx_gt_min", 0, 0, 0},
    [BUS] = {"debug.xegfxaccel_iop_xe_boost_us", 0, 0, 0}, [BMHZ] = {"debug.xegfxaccel_iop_xe_boost_mhz", 0, 0, 0},
    [BFL] = {"debug.xegfxaccel_iop_xe_boost_floor", 0, 0, 0},
};
int sysctlbyname(const char *n, void *old, size_t *ol, void *nw, size_t nl) {
    (void)nl;
    if (!strncmp(n, "debug.arlhwp", 12)) { puts("FAIL: debug.arlhwp touched"); exit(1); }
    if (!strcmp(n, "debug.xegfx_gt") && old) {
        *ol = (size_t)snprintf(old, *ol, "slpc 1 act 1450 req 2250 min %d max 2250 rp0 2250 rp1 800 rpn 800 boost 2250 MHz", K[GTMIN].v);
        return 0;
    }
    for (int i = 0; i < NK; i++) if (!strcmp(n, K[i].n)) {
        if (nw) { K[i].writes++; if (K[i].err) { errno = K[i].err; return -1; } K[i].v = *(int *)nw; return 0; }
        if (old) *(int *)old = K[i].v;
        if (ol) *ol = sizeof(int);
        return 0;
    }
    errno = ENOENT; return -1;
}
static int total(void) { int t = 0; for (int i = 0; i < NK; i++) t += K[i].writes; return t; }
static int raises(void) { return K[MPL1].writes + K[SPL1].writes + K[MPL2].writes + K[SPL2].writes; }

// ---- fake power source: 1 AC, 0 battery, -1 no information
static int fSource = 1;
CFTypeRef IOPSCopyPowerSourcesInfo(void) { return fSource < 0 ? NULL : CFRetain(CFSTR("fake")); }
CFStringRef IOPSGetProvidingPowerSourceType(CFTypeRef i) { (void)i; return fSource ? CFSTR(kIOPMACPowerKey) : CFSTR(kIOPMBatteryPowerKey); }

static void run(double s) { CFAbsoluteTime e = CFAbsoluteTimeGetCurrent() + s, n; while ((n = CFAbsoluteTimeGetCurrent()) < e) CFRunLoopRunInMode(kCFRunLoopDefaultMode, e - n, false); }
static void source(int s) { fSource = s; ps_changed(NULL); }
// steady state on one source with the user's kind of profiles, then forget the writes that led there
static void steady(int ac) {
    gPsGen++; gPsPending = 0; gLowerHoldUntil = 0; gBdTripLatched = 0; gBdWroteZero = 0; gLastApply[0] = 0; failed_clear();
    gCfg.ac = (profile_t){ 0, 1024, 1024, -1, 100, 1, 2250, 0, "custom" };
    gCfg.dc = (profile_t){ 0, 45, 65, -1, -1, 0, 1200, 0, "custom" };
    gCfg.control = 1; gCfg.autoclamp = 1;
    for (int i = 0; i < NK; i++) K[i].err = 0;
    K[BD].v = 1; K[PL4].v = 60; K[SPL2].v = 65;
    fSource = gSourceAC = ac; apply_profile("test start");
    for (int i = 0; i < NK; i++) K[i].writes = 0;
}
#define LIMITS(a, b) (K[MPL1].v == (a) && K[SPL1].v == (a) && K[MPL2].v == (b) && K[SPL2].v == (b))

// ---- a real client connection, for set_profile and Undo
static xpc_connection_t gClient;
static int send_profile(const char *which, const profile_t *p) {
    __block int rc = -1;
    xpc_object_t m = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(m, "cmd", "set_profile"); xpc_dictionary_set_string(m, "which", which);
    xpc_dictionary_set_string(m, "preset", p->preset);
#define P(f) xpc_dictionary_set_int64(m, #f, p->f);
    P(epp) P(pl1) P(pl2) P(pl3) P(pl4) P(turbo) P(gpu_min) P(bdprochot)
    xpc_connection_send_message_with_reply(gClient, m, dispatch_get_main_queue(), ^(xpc_object_t r) {
        if (xpc_get_type(r) == XPC_TYPE_DICTIONARY) rc = (int)xpc_dictionary_get_int64(r, "rc");
    });
    xpc_release(m);
    for (int i = 0; i < 50 && rc == -1; i++) run(0.02);
    return rc;
}
static void connect_client(void) {
    xpc_connection_t l = xpc_connection_create(NULL, dispatch_get_main_queue());
    xpc_connection_set_event_handler(l, ^(xpc_object_t peer) {
        if (xpc_get_type(peer) != XPC_TYPE_CONNECTION) return;
        xpc_connection_set_target_queue((xpc_connection_t)peer, dispatch_get_main_queue());
        xpc_connection_set_event_handler((xpc_connection_t)peer, ^(xpc_object_t ev) {
            if (xpc_get_type(ev) == XPC_TYPE_DICTIONARY) handle((xpc_connection_t)peer, ev);
        });
        xpc_connection_resume((xpc_connection_t)peer);
    });
    xpc_connection_resume(l);
    gClient = xpc_connection_create_from_endpoint(xpc_endpoint_create(l));
    xpc_connection_set_event_handler(gClient, ^(xpc_object_t e) { (void)e; });
    xpc_connection_resume(gClient);
}

int main(void) {
    // plug in: limits at once, everything else after the 2 s
    steady(0); CHECK(LIMITS(45, 65) && K[GTMIN].v == 1200 && K[BD].v == 0, "battery profile not in place");
    source(1);
    CHECK(LIMITS(1024, 1024), "plug: limits not raised at once (%d/%d %d/%d)", K[MPL1].v, K[MPL2].v, K[SPL1].v, K[SPL2].v);
    CHECK(total() == raises(), "plug: something besides PL1/PL2 was written at once");
    run(1.5); CHECK(K[GTMIN].v == 1200 && K[FLOOR].v == 0 && K[PL4].writes == 0, "plug: full profile came before the delay");
    run(1.0); CHECK(K[GTMIN].v == 2250 && K[FLOOR].v == 1 && K[PL4].v == 100, "plug: full profile missing after the delay");
    CHECK(raises() == 4, "plug: %d limit writes, want 4", raises());

    // unplug: nothing for 2 s, then the limits, and the GT floor another 10 s later
    steady(1); source(0); run(1.5);
    CHECK(total() == 0 && LIMITS(1024, 1024), "unplug: written before the delay");
    run(1.0); CHECK(LIMITS(45, 65) && K[FLOOR].v == 0, "unplug: battery limits missing after the delay");
    CHECK(K[GTMIN].v == 2250, "unplug: GT floor lowered inside the hold");
    run(11.5); CHECK(K[GTMIN].v == 1200, "unplug: GT floor never lowered");

    // unplug and back within the delay: no write at all
    steady(1); source(0); run(0.6); source(1); run(2.6);
    CHECK(total() == 0 && gSourceAC == 1 && !gPsPending, "short unplug: %d writes", total());

    // plug and out again within the delay: the raise is taken back once, 2 s after the last change
    steady(0); source(1); run(0.6); source(0); run(1.6);
    CHECK(LIMITS(1024, 1024), "short plug: lowered before the source was stable");
    run(0.9); CHECK(LIMITS(45, 65) && gSourceAC == 0, "short plug: battery limits not restored");
    CHECK(K[GTMIN].writes == 0 && K[FLOOR].writes == 0 && K[PL4].writes == 0, "short plug: AC-only values were written");

    // rapid toggling: one raise, no lowering while it bounces, full AC profile at the end
    steady(0); for (int i = 0; i < 5; i++) { source(1); run(0.15); source(0); run(0.15); } source(1);
    CHECK(raises() == 4 && LIMITS(1024, 1024), "bounce: %d limit writes, want 4", raises());
    run(2.4); CHECK(raises() == 4 && K[GTMIN].v == 2250 && K[FLOOR].v == 1 && gSourceAC == 1, "bounce: AC profile incomplete");

    // battery-percent notifications on a steady source do nothing
    steady(0); for (int i = 0; i < 3; i++) source(0); run(0.1);
    CHECK(total() == 0 && !gPsPending, "same source: %d writes", total());

    // unknown source is not proof of a charger: wait
    steady(0); source(-1); CHECK(total() == 0, "unknown source raised the limits");
    run(2.4); CHECK(LIMITS(1024, 1024), "unknown source: 1.1.1 treats it as AC after the delay");

    // helper not in control: nothing
    steady(0); gCfg.control = 0; source(1); run(2.4); CHECK(total() == 0, "written with control off");

    // AC profile below the battery profile: lowering waits, also on a plug-in
    steady(0); gCfg.ac.pl1 = 28; gCfg.ac.pl2 = 100; source(1);
    CHECK(K[MPL1].v == 45 && K[SPL1].v == 45 && K[MPL2].v == 100 && K[SPL2].v == 100, "mixed: a limit was lowered at once or not raised");
    run(2.4); CHECK(LIMITS(28, 100), "mixed: AC limits missing after the delay");

    // a write refused during the change is tried again with the full profile
    steady(0); K[MPL1].err = EIO; source(1); K[MPL1].err = 0;
    run(2.4); CHECK(LIMITS(1024, 1024), "refused early write was not retried");
    // a write the kernel is known to refuse is not repeated
    steady(0); K[SPL2].err = EIO; failed_add(kPL[3], 1024); source(1); CHECK(K[SPL2].writes == 0, "known refusal repeated");

    // BD PROCHOT guard: the early raise never writes it, and a trip on battery survives the change
    steady(0); K[BD].v = 1; /* the kernel guard re-enabled it at 95 C */ source(1);
    CHECK(K[BD].v == 1 && K[BD].writes == 0, "guard: BD PROCHOT written at once");
    run(2.4); CHECK(K[BD].v == 1 && K[BD].writes == 0 && gBdTripLatched, "guard: trip was undone by the plug-in");
    source(0); run(2.4); source(1); run(2.4); CHECK(K[BD].v == 1 && K[BD].writes == 0, "guard: trip was undone later");
    steady(0); gCfg.dc.bdprochot = 1; apply_profile("t"); K[BD].writes = 0; source(1); run(1.5);
    CHECK(K[BD].v == 1 && K[BD].writes == 0, "guard: BD PROCHOT switched off before the delay");

    // saved profiles and Undo, also in the middle of a change
    steady(0); connect_client(); config_save();
    config_t want = gCfg; source(1); run(2.4); config_load();
    CHECK(!memcmp(&want, &gCfg, sizeof want), "saved profiles changed by a plug-in");
    steady(0); source(1);
    profile_t before = gCfg.ac, edit = before; edit.pl1 = 60; edit.pl2 = 80;
    CHECK(send_profile("ac", &edit) == 0 && LIMITS(60, 80), "save during a change not applied");
    CHECK(send_profile("ac", &before) == 0 && LIMITS(1024, 1024), "Undo during a change not applied");
    run(2.4); CHECK(LIMITS(1024, 1024) && K[GTMIN].v == 2250, "profile wrong after Undo");
    config_load(); CHECK(gCfg.ac.pl1 == 1024 && gCfg.dc.pl1 == 45, "Undo not saved");

    // idle: the state file is only rewritten when something in it changed
    steady(1); periodic(); struct stat a, b; stat(FILE_STATE, &a); periodic(); stat(FILE_STATE, &b);
    CHECK(a.st_ino == b.st_ino && total() == 0, "idle: state file rewritten without a change");
    gClampClears++; periodic(); stat(FILE_STATE, &b); CHECK(a.st_ino != b.st_ino, "state file not updated after a change");
    unlink(FILE_STATE); periodic(); CHECK(stat(FILE_STATE, &b) == 0, "deleted state file not written again");

    // kill switch: 1.1.0 behaviour
    steady(1); fclose(fopen(FILE_LEGACY, "w")); source(0); CHECK(LIMITS(45, 65), "no-debounce file ignored"); unlink(FILE_LEGACY);

    printf("helper power-source tests: %d checks, %d failed\n", checks, fails);
    return fails != 0;
}
