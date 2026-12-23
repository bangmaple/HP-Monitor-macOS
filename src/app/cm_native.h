// cm_native.h - C helpers for CoreMonitor (IOReport pmtelemetry, host_processor_info, SMC, core-type map).
// All read-only. No MSR access, no sysctl writes, never touches debug.arlhwp.* (privileged writes go through the helper).
#ifndef CM_NATIVE_H
#define CM_NATIVE_H
#include <stdint.h>

#define CM_MAXCPU 64

enum { CM_P = 0, CM_E = 1, CM_LPE = 2, CM_UNKNOWN = 3 };

typedef struct {
    int    ncpu;
    double interval;            // seconds since previous sample
    double util[CM_MAXCPU];     // % busy (host_processor_info: user+sys+nice ticks)
    int    haveFreq;            // 1 if IOReport pmtelemetry ACNT/MCNT present
    double mhz[CM_MAXCPU];      // effective MHz while in C0 = dACNT/dMCNT * TSC
    double c0[CM_MAXCPU];       // % C0 residency = dMCNT / (dt * TSC)
    int    havePower;
    double pkgW, coresW, gtW;   // RAPL energy-counter deltas (IOReport)
    char   limits[256];         // "CPU LIMIT ..." events active in the interval
} cm_sample;

int    cm_init(void);                         // returns ncpu
int    cm_sample_now(cm_sample *out);         // delta since previous call (first call primes, returns 0)
int    cm_core_types(int *types, int max, char *src, int srclen);
double cm_tsc_mhz(void);
int    cm_smc_open(void);
double cm_smc_read(const char *key);          // -1000 if missing
// 1.1.0: exact-name sysctl reads for the Performance section (read-only, no root). Refuse debug.arlhwp.* (panics).
int    cm_sysctl_int(const char *name, int *out);           // 0 ok, -1 missing/refused
int    cm_sysctl_str(const char *name, char *buf, int cap); // length, -1 missing/refused
// 2.2.0: memory, network and block-device counters (read-only, no root)
typedef struct { uint64_t total, app, wired, compressed, cached, freeb, swapUsed, swapTotal; int pressure; } cm_mem;   // bytes; pressure 1/2/4, 0 unknown
typedef struct { char name[16]; uint64_t rx, tx; int up; } cm_if;
int    cm_mem_now(cm_mem *out);                             // 0 ok
int    cm_net_list(cm_if *out, int max);                    // physical and tunnel interfaces, 64-bit byte counters
int    cm_disk_bytes(uint64_t *rd, uint64_t *wr);           // sum over block storage drivers; 0 ok
int    cm_sysctl_time(const char *name, double *out);       // struct timeval sysctl (kern.boottime ...) as Unix time
#endif
