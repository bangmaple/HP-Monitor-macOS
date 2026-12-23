// cm_native.c - see cm_native.h
#include "cm_native.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <pthread.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/processor_info.h>
#include <sys/sysctl.h>
#include <IOKit/IOKitLib.h>
#include <CoreFoundation/CoreFoundation.h>

// ---------------- IOReport (private, /usr/lib/libIOReport.dylib) ----------------
typedef struct IOReportSubscriptionRef *IOReportSubscriptionRef;
extern CFDictionaryRef IOReportCopyChannelsInGroup(CFStringRef, CFStringRef, uint64_t, uint64_t, uint64_t);
extern IOReportSubscriptionRef IOReportCreateSubscription(void *, CFMutableDictionaryRef, CFMutableDictionaryRef *, uint64_t, CFTypeRef);
extern CFDictionaryRef IOReportCreateSamples(IOReportSubscriptionRef, CFMutableDictionaryRef, CFTypeRef);
extern CFDictionaryRef IOReportCreateSamplesDelta(CFDictionaryRef, CFDictionaryRef, CFTypeRef);
extern CFStringRef IOReportChannelGetChannelName(CFDictionaryRef);
extern CFStringRef IOReportChannelGetSubGroup(CFDictionaryRef);
extern int64_t IOReportSimpleGetIntegerValue(CFDictionaryRef, int32_t);
extern int IOReportChannelGetFormat(CFDictionaryRef);

static IOReportSubscriptionRef gSub;
static CFMutableDictionaryRef gSubCh;
static CFDictionaryRef gPrevIOR;
static double gEnergyUnit = 1.0 / 16384.0;
static double gTscHz = 3686400000.0;
static int gNcpu = 0;
static uint64_t gPrevNs = 0;
static unsigned int *gPrevTicks = NULL;   // CPU_STATE_MAX per cpu

typedef struct { int64_t acnt[CM_MAXCPU], mcnt[CM_MAXCPU]; int64_t pkgE, ppE, gtE, unit; char lim[256]; int n; } iorv;

static void ior_parse(CFDictionaryRef d, iorv *v) {
    memset(v, 0, sizeof *v);
    CFArrayRef arr = CFDictionaryGetValue(d, CFSTR("IOReportChannels"));
    if (!arr) return;
    for (CFIndex i = 0; i < CFArrayGetCount(arr); i++) {
        CFDictionaryRef c = CFArrayGetValueAtIndex(arr, i);
        if (IOReportChannelGetFormat(c) != 1) continue;
        char n[128] = "", g[64] = "";
        CFStringRef cs = IOReportChannelGetChannelName(c); if (cs) CFStringGetCString(cs, n, sizeof n, kCFStringEncodingUTF8);
        CFStringRef gs = IOReportChannelGetSubGroup(c); if (gs) CFStringGetCString(gs, g, sizeof g, kCFStringEncodingUTF8);
        int64_t x = IOReportSimpleGetIntegerValue(c, 0); int k;
        if (!strcmp(g, "msr limits")) {
            if (x > 0 && !strncmp(n, "CPU LIMIT ", 10) && strlen(v->lim) + strlen(n) < 240) {
                if (v->lim[0]) strcat(v->lim, ",");
                strcat(v->lim, n + 10);
            }
            continue;
        }
        if (strcmp(g, "msr")) continue;
        if (sscanf(n, "MSR_IA32_ACNT %d", &k) == 1 && k >= 0 && k < CM_MAXCPU) { v->acnt[k] = x; if (k + 1 > v->n) v->n = k + 1; }
        else if (sscanf(n, "MSR_IA32_MCNT %d", &k) == 1 && k >= 0 && k < CM_MAXCPU) v->mcnt[k] = x;
        else if (!strcmp(n, "MSR_IA32_PKG_ENERGY_STATUS")) v->pkgE = x;
        else if (!strcmp(n, "MSR_IA32_PP0_ENERGY_STATUS")) v->ppE = x;
        else if (!strcmp(n, "MSR_IA32_PP1_ENERGY_STATUS")) v->gtE = x;
        else if (!strcmp(n, "MSR_IA32_PKG_POWER_SKU_UNIT")) v->unit = x;
    }
}

static uint64_t now_ns(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return mach_absolute_time() * tb.numer / tb.denom;
}

double cm_tsc_mhz(void) { return gTscHz / 1e6; }

int cm_init(void) {
    int64_t tsc = 0; size_t sz = sizeof tsc;
    if (sysctlbyname("machdep.tsc.frequency", &tsc, &sz, NULL, 0) == 0 && tsc > 0) gTscHz = (double)tsc;
    int n = 0; sz = sizeof n;
    if (sysctlbyname("hw.logicalcpu", &n, &sz, NULL, 0) != 0 || n <= 0) n = 1;
    if (n > CM_MAXCPU) n = CM_MAXCPU;
    gNcpu = n;
    gPrevTicks = calloc((size_t)CM_MAXCPU * CPU_STATE_MAX, sizeof(unsigned int));

    CFDictionaryRef ch = IOReportCopyChannelsInGroup(CFSTR("pmtelemetry_cpu"), NULL, 0, 0, 0);
    if (ch) {
        CFMutableDictionaryRef m = CFDictionaryCreateMutableCopy(NULL, 0, ch);
        CFRelease(ch);
        gSub = IOReportCreateSubscription(NULL, m, &gSubCh, 0, NULL);
        CFRelease(m);
        if (gSub) {
            gPrevIOR = IOReportCreateSamples(gSub, gSubCh, NULL);
            if (gPrevIOR) {
                iorv a; ior_parse(gPrevIOR, &a);
                int esu = (int)((a.unit >> 8) & 0x1f);
                if (esu > 0) gEnergyUnit = 1.0 / (double)(1u << esu);
            }
        }
    }
    return gNcpu;
}

int cm_sample_now(cm_sample *o) {
    memset(o, 0, sizeof *o);
    uint64_t t = now_ns();
    double dt = gPrevNs ? (t - gPrevNs) * 1e-9 : 0;
    int primed = gPrevNs != 0;
    gPrevNs = t;
    o->interval = dt;

    // utilization
    natural_t cnt = 0; processor_info_array_t info = NULL; mach_msg_type_number_t ninfo = 0;
    if (host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &cnt, &info, &ninfo) == KERN_SUCCESS) {
        int n = (int)cnt; if (n > CM_MAXCPU) n = CM_MAXCPU;
        o->ncpu = n;
        for (int i = 0; i < n; i++) {
            unsigned int *cur = (unsigned int *)&info[i * CPU_STATE_MAX];
            unsigned int *prv = &gPrevTicks[i * CPU_STATE_MAX];
            unsigned int du = cur[CPU_STATE_USER] - prv[CPU_STATE_USER], ds = cur[CPU_STATE_SYSTEM] - prv[CPU_STATE_SYSTEM];
            unsigned int dn = cur[CPU_STATE_NICE] - prv[CPU_STATE_NICE], di = cur[CPU_STATE_IDLE] - prv[CPU_STATE_IDLE];
            double tot = (double)du + ds + dn + di;
            o->util[i] = (primed && tot > 0) ? 100.0 * (du + ds + dn) / tot : 0;
            memcpy(prv, cur, sizeof(unsigned int) * CPU_STATE_MAX);
        }
        vm_deallocate(mach_task_self(), (vm_address_t)info, ninfo * sizeof(integer_t));
    } else {
        o->ncpu = gNcpu;
    }

    // frequency / C0 / power (IOReport)
    if (gSub && gPrevIOR) {
        CFDictionaryRef cur = IOReportCreateSamples(gSub, gSubCh, NULL);
        if (cur) {
            CFDictionaryRef d = IOReportCreateSamplesDelta(gPrevIOR, cur, NULL);
            CFRelease(gPrevIOR); gPrevIOR = cur;
            if (d && primed && dt > 0.05) {
                iorv v; ior_parse(d, &v);
                double ticks = dt * gTscHz;
                if (v.n > 0) {
                    o->haveFreq = 1;
                    for (int i = 0; i < v.n && i < CM_MAXCPU; i++) {
                        o->mhz[i] = v.mcnt[i] > 0 ? (double)v.acnt[i] / (double)v.mcnt[i] * gTscHz / 1e6 : 0;
                        double c0 = v.mcnt[i] / ticks * 100.0;
                        o->c0[i] = c0 > 100 ? 100 : (c0 < 0 ? 0 : c0);
                    }
                    if (v.n > o->ncpu) o->ncpu = v.n;
                }
                if (v.pkgE > 0 || v.ppE > 0) {
                    o->havePower = 1;
                    o->pkgW = v.pkgE * gEnergyUnit / dt;
                    o->coresW = v.ppE * gEnergyUnit / dt;
                    o->gtW = v.gtE * gEnergyUnit / dt;
                }
                snprintf(o->limits, sizeof o->limits, "%s", v.lim);
            }
            if (d) CFRelease(d);
        }
    }
    return primed;
}

// ---------------- core types ----------------
// 1) ThinkBookHWPFix debug.hphwp.status (CPUID 0x1A run on every CPU at boot, indexed by cpu_number()).
//    Safe in 1.1.2+: the handler only formats cached values + package MSRs on the calling CPU (no rendezvous).
//    debug.arlhwp.* (1.1.1) is NEVER read.
// 2) Userland: many short threads run CPUID 0x1F (x2APIC id) + 0x1A (core type); xnu numbers logical CPUs in
//    ascending APIC-id order, so sorting the APIC ids gives cpu_number -> type.
// 3) Fallback: Core Ultra 7 255H layout.
static inline void cpuid(uint32_t leaf, uint32_t sub, uint32_t r[4]) {
    __asm__ __volatile__("cpuid" : "=a"(r[0]), "=b"(r[1]), "=c"(r[2]), "=d"(r[3]) : "a"(leaf), "c"(sub));
}
typedef struct { uint32_t apic; int type; } cid;
static cid gIds[CM_MAXCPU]; static volatile int gNIds, gStop; static pthread_mutex_t gMx = PTHREAD_MUTEX_INITIALIZER;
static uint32_t gTopo = 0x1F;
static void *disc(void *a) {
    (void)a; uint64_t t0 = now_ns();
    while (!gStop && now_ns() - t0 < 300000000ull) {
        uint32_t r[4]; cpuid(gTopo, 0, r); uint32_t apic = r[3];
        cpuid(0x1A, 0, r); int ty = ((r[0] >> 24) & 0xFF) == 0x40 ? CM_P : ((r[0] >> 24) & 0xFF) == 0x20 ? ((r[0] & 0xFFFFFF) == 2 ? CM_LPE : CM_E) : CM_UNKNOWN;
        uint32_t r2[4]; cpuid(gTopo, 0, r2);
        if (r2[3] == apic) {
            pthread_mutex_lock(&gMx);
            int f = 0; for (int i = 0; i < gNIds; i++) if (gIds[i].apic == apic) { f = 1; break; }
            if (!f && gNIds < CM_MAXCPU) { gIds[gNIds].apic = apic; gIds[gNIds].type = ty; gNIds++; }
            pthread_mutex_unlock(&gMx);
        }
        volatile int x = 0; for (int i = 0; i < 20000; i++) x += i;
    }
    return NULL;
}

int cm_core_types(int *types, int max, char *src, int srclen) {
    int n = gNcpu ? gNcpu : 16; if (n > max) n = max;
    for (int i = 0; i < n; i++) types[i] = CM_UNKNOWN;
    // 1) HWPFix
    size_t sz = 0;
    if (!getenv("CM_NO_HWPFIX") && sysctlbyname("debug.hphwp.status", NULL, &sz, NULL, 0) == 0 && sz > 0 && sz < 65536) {
        char *b = malloc(sz + 1);
        if (b && sysctlbyname("debug.hphwp.status", b, &sz, NULL, 0) == 0) {
            b[sz] = 0; int got = 0;
            for (char *p = strstr(b, "CPU"); p; p = strstr(p + 3, "CPU")) {
                int id; char k[3] = {0};
                if (sscanf(p, "CPU%d[%2c", &id, k) == 2 && id >= 0 && id < n) {
                    types[id] = !strncmp(k, "P ", 2) ? CM_P : !strncmp(k, "LP", 2) ? CM_LPE : !strncmp(k, "E ", 2) ? CM_E : CM_UNKNOWN;
                    if (types[id] != CM_UNKNOWN) got++;
                }
            }
            free(b);
            if (got == n) { snprintf(src, srclen, "HWPFix debug.hphwp.status (CPUID 0x1A per CPU)"); return n; }
        } else free(b);
    }
    // 2) userland CPUID discovery
    uint32_t r[4]; cpuid(0, 0, r); if (r[0] < 0x1F) gTopo = 0x0B;
    int nt = n * 2; pthread_t th[2 * CM_MAXCPU]; gStop = 0; gNIds = 0;
    for (int i = 0; i < nt; i++) pthread_create(&th[i], NULL, disc, NULL);
    for (int w = 0; w < 300 && gNIds < n; w++) usleep(1000);
    gStop = 1; for (int i = 0; i < nt; i++) pthread_join(th[i], NULL);
    if (gNIds == n) {
        for (int i = 0; i < n; i++) for (int j = i + 1; j < n; j++)
            if (gIds[j].apic < gIds[i].apic) { cid x = gIds[i]; gIds[i] = gIds[j]; gIds[j] = x; }
        for (int i = 0; i < n; i++) types[i] = gIds[i].type;
        snprintf(src, srclen, "CPUID 0x1A/0x1F from user threads (APIC-id order)");
        return n;
    }
    // 3) fallback
    static const int def[16] = {0,0,1,1,1,1,1,1,1,1,0,0,0,0,2,2};
    for (int i = 0; i < n; i++) types[i] = (n == 16) ? def[i] : CM_UNKNOWN;
    snprintf(src, srclen, "built-in Core Ultra 7 255H layout (fallback)");
    return n;
}

// ---------------- SMC (VirtualSMC / SMCProcessor keys, read only) ----------------
typedef struct { char major, minor, build, reserved[1]; uint16_t release; } SMCVers;
typedef struct { uint16_t version, length; uint32_t cpuPLimit, gpuPLimit, memPLimit; } SMCPLimit;
typedef struct { uint32_t dataSize, dataType; char dataAttributes; } SMCKeyInfo;
typedef struct { uint32_t key; SMCVers vers; SMCPLimit pLimitData; SMCKeyInfo keyInfo; char result, status, data8; uint32_t data32; unsigned char bytes[32]; } SMCParam;
static io_connect_t gSmc;
int cm_smc_open(void) {
    if (gSmc) return 0;
    io_service_t s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!s) return -1;
    int r = IOServiceOpen(s, mach_task_self(), 0, &gSmc); IOObjectRelease(s);
    if (r) gSmc = 0;
    return r ? -1 : 0;
}
static int smc_call(SMCParam *in, SMCParam *out) { size_t o = sizeof(*out); return IOConnectCallStructMethod(gSmc, 2, in, sizeof(*in), out, &o); }
double cm_smc_read(const char *k) {
    if (!gSmc || strlen(k) != 4) return -1000;
    SMCParam in = {0}, out = {0};
    in.key = (uint32_t)k[0] << 24 | (uint32_t)k[1] << 16 | (uint32_t)k[2] << 8 | (uint32_t)k[3];
    in.data8 = 9; if (smc_call(&in, &out) || out.result) return -1000;
    SMCKeyInfo ki = out.keyInfo;
    char t[5] = {(char)(ki.dataType >> 24), (char)(ki.dataType >> 16), (char)(ki.dataType >> 8), (char)ki.dataType, 0};
    memset(&out, 0, sizeof out); in.keyInfo = ki; in.data8 = 5; if (smc_call(&in, &out) || out.result) return -1000;
    if (!strcmp(t, "sp78")) return (int16_t)(out.bytes[0] << 8 | out.bytes[1]) / 256.0;
    if (!strcmp(t, "sp96")) return (int16_t)(out.bytes[0] << 8 | out.bytes[1]) / 64.0;
    if (!strcmp(t, "flt ")) { float f; memcpy(&f, out.bytes, 4); return f; }
    if (!strcmp(t, "fpe2")) return (out.bytes[0] << 8 | out.bytes[1]) / 4.0;
    if (!strcmp(t, "ui8 ") || ki.dataSize == 1) return out.bytes[0];
    if (!strcmp(t, "ui16")) return out.bytes[0] << 8 | out.bytes[1];
    return -1000;
}

// ---------------- 1.1.0: exact-name sysctl reads (never enumerate, never debug.arlhwp.*) ----------------
static int cm_name_ok(const char *n) { return n && strncmp(n, "debug.arlhwp", 12) != 0; }
int cm_sysctl_int(const char *name, int *out) {
    if (!cm_name_ok(name)) return -1;
    int v = 0; size_t len = sizeof v;
    if (sysctlbyname(name, &v, &len, NULL, 0) != 0 || len != sizeof v) return -1;
    *out = v; return 0;
}
int cm_sysctl_str(const char *name, char *buf, int cap) {
    if (!cm_name_ok(name) || !buf || cap < 2) return -1;
    size_t len = (size_t)cap - 1;
    if (sysctlbyname(name, buf, &len, NULL, 0) != 0) return -1;
    if (len >= (size_t)cap) len = (size_t)cap - 1;
    buf[len] = 0;
    return (int)len;
}

// ---------------- 2.2.0: memory, network, block devices, timeval sysctls (all read-only, no root) ----------------
#include <sys/socket.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/route.h>

int cm_sysctl_time(const char *name, double *out) {
    if (!cm_name_ok(name)) return -1;
    struct timeval tv = {0, 0}; size_t len = sizeof tv;
    if (sysctlbyname(name, &tv, &len, NULL, 0) != 0 || len != sizeof tv || tv.tv_sec <= 0) return -1;
    *out = (double)tv.tv_sec + tv.tv_usec / 1e6; return 0;
}

int cm_mem_now(cm_mem *o) {
    memset(o, 0, sizeof *o);
    size_t len = sizeof o->total;
    if (sysctlbyname("hw.memsize", &o->total, &len, NULL, 0) != 0) return -1;
    vm_statistics64_data_t vm; mach_msg_type_number_t n = HOST_VM_INFO64_COUNT;
    static mach_port_t host = MACH_PORT_NULL;
    if (host == MACH_PORT_NULL) host = mach_host_self();
    if (host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vm, &n) != KERN_SUCCESS) return -1;
    uint64_t pg = vm_kernel_page_size;
    uint64_t anon = vm.internal_page_count, purge = vm.purgeable_count;
    o->app = (anon > purge ? anon - purge : 0) * pg;            // as Activity Monitor counts "App Memory"
    o->wired = (uint64_t)vm.wire_count * pg;
    o->compressed = (uint64_t)vm.compressor_page_count * pg;
    o->cached = ((uint64_t)vm.external_page_count + purge) * pg;
    o->freeb = (uint64_t)(vm.free_count - vm.speculative_count) * pg;
    struct xsw_usage sw; len = sizeof sw;
    if (sysctlbyname("vm.swapusage", &sw, &len, NULL, 0) == 0) { o->swapUsed = sw.xsu_used; o->swapTotal = sw.xsu_total; }
    int p = 0; len = sizeof p;
    if (sysctlbyname("kern.memorystatus_vm_pressure_level", &p, &len, NULL, 0) == 0) o->pressure = p;
    return 0;
}

int cm_net_list(cm_if *out, int max) {
    int mib[6] = { CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0 };
    size_t len = 0; int n = 0;
    if (sysctl(mib, 6, NULL, &len, NULL, 0) != 0 || len == 0) return 0;
    len += 4096;                                                // interfaces can appear between the two calls
    char *buf = malloc(len);
    if (!buf) return 0;
    if (sysctl(mib, 6, buf, &len, NULL, 0) != 0) { free(buf); return 0; }
    for (char *p = buf; p + sizeof(struct if_msghdr) <= buf + len && n < max; ) {
        struct if_msghdr *h = (struct if_msghdr *)(void *)p;
        if (h->ifm_msglen == 0) break;
        if (h->ifm_type == RTM_IFINFO2 && p + sizeof(struct if_msghdr2) <= buf + len) {
            struct if_msghdr2 *m = (struct if_msghdr2 *)(void *)p;
            char nm[IF_NAMESIZE] = "";
            if (if_indextoname(m->ifm_index, nm) && (!strncmp(nm, "en", 2) || !strncmp(nm, "utun", 4))) {
                snprintf(out[n].name, sizeof out[n].name, "%s", nm);
                out[n].rx = m->ifm_data.ifi_ibytes; out[n].tx = m->ifm_data.ifi_obytes;
                out[n].up = (m->ifm_flags & IFF_UP) && (m->ifm_flags & IFF_RUNNING);
                n++;
            }
        }
        p += h->ifm_msglen;
    }
    free(buf);
    return n;
}

int cm_disk_bytes(uint64_t *rd, uint64_t *wr) {
    *rd = *wr = 0;
    io_iterator_t it = 0; int found = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &it) != KERN_SUCCESS) return -1;
    for (io_object_t s; (s = IOIteratorNext(it)); IOObjectRelease(s)) {
        CFTypeRef d = IORegistryEntryCreateCFProperty(s, CFSTR("Statistics"), kCFAllocatorDefault, 0);
        if (!d) continue;
        if (CFGetTypeID(d) == CFDictionaryGetTypeID()) {
            CFNumberRef r = CFDictionaryGetValue(d, CFSTR("Bytes (Read)")), w = CFDictionaryGetValue(d, CFSTR("Bytes (Write)"));
            int64_t v = 0;
            if (r && CFNumberGetValue(r, kCFNumberSInt64Type, &v)) { *rd += (uint64_t)v; found = 1; }
            if (w && CFNumberGetValue(w, kCFNumberSInt64Type, &v)) *wr += (uint64_t)v;
        }
        CFRelease(d);
    }
    IOObjectRelease(it);
    return found ? 0 : -1;
}
