#!/bin/bash
# Boot-time XeGfx/XeMTL tuning + event-driven AC/battery power policy for HP ProBook 4 G1i (Arc 140T).
# Replaces /usr/local/bin/xegfx-hp-tune.sh (same LaunchDaemon org.hp.xegfx-tune). The boot part (XeMTL flags,
# spvcache, sleep policy, boost_mhz) is unchanged from usb/arc-xegfx/xegfx-hp-tune.sh; the power part is new:
#  * reacts to powerd's power-source notification (hp-powerwatch, IOPSNotificationCreateRunLoopSource)
#    within milliseconds, instead of polling pmset every 15 s (seen: battery profile applied 6 s late);
#  * writes the GT floor race-free: XeGfxAccel's burst boost saves gt_min, raises it and restores the SAVED value
#    after hold_ms, so a write that lands mid-boost is undone (seen 04:29:54: battery floor 800 -> back to 1800).
#    We block new boosts (boost_us=0), wait for debug.xegfxaccel_iop_xe_boost_floor==0, then write;
#  * AC: no boost (boost only fires when boost_mhz > gt_min; at floor 1800 / boost 2000 it flapped 2-3x/s and each
#    raise is an SLPC H2G round trip in the flip worker, while act freq was already below 1800 - power-limited);
#  * battery: floor ramps down in steps (no cliff mid-animation); AC: floor goes up at once;
#  * CPU on battery: profile 'balanced' keeps Low Power Mode OFF (no 5.1 -> 2.8 GHz cliff) and leaves XCPM's own
#    HWP EPP (CPUFriend epp 0x30, idle/background cores 0xC8) alone, like a real MacBook; 'saver' = old behaviour
#    (LPM 2.8 GHz cap); 'performance' = battery identical to AC.
#  * CPU EPP per power source (usb/cpu-freq, 2026-12-14): ONLY through ThinkBookHWPFix 1.1.2-hp's debug.hphwp.epp_override,
#    and only after `sysctl -n debug.hphwp.version` reports >= 112 (the rendezvous-free build: a write just stores the value,
#    each core applies it at its next XCPM P-state call). With the old 1.1.1 kext (debug.arlhwp) nothing is written.
#    -1 = leave XCPM/CPUFriend EPP (0x30 on this machine). balanced: AC -1, battery 0x80; performance: -1/-1;
#    saver: AC -1, battery 0xC0. Low Power Mode stays OFF in every profile (user rule).
#  * NEVER touches debug.arlhwp.* (ThinkBookHWPFix 1.1.1): its status read AND its epp_override/enable/per_core writes run
#    mp_rendezvous_no_intrs on all 16 CPUs; on 2026-12-14 19:10 a `sysctl` read of it panicked the machine
#    ("mp_rv_action() entry: 15 of 16 responses"). Only pmset, debug.xegfx* and machdep.xcpm are used here.
# Profile: /var/db/xegfx/power-profile (balanced|performance|saver), switch with: sudo hp-power-profile <name>
# Status (world-readable): /var/run/hp-power-switch.state   Log: /var/db/xegfx/hp-tune.log
LOG=/var/db/xegfx/hp-tune.log
# core-monitor-perf 2026-12-16: while CoreMonitor's helper owns the CPU/GPU knobs (this flag exists), this script does NOT
# write epp_override, the GT floor/boost or pmset lowpowermode; it keeps the boot part, sleep policy and the state file.
# The helper removes the flag and sends SIGHUP when the user hands control back ("CoreMonitor controls CPU/GPU" off).
CM_OWNER="/Library/Application Support/CoreMonitor/owns-cpu-gpu"
cm_owned(){ [ -f "$CM_OWNER" ]; }
PROFILE_FILE=/var/db/xegfx/power-profile
STATE=/var/run/hp-power-switch.state
PIDFILE=/var/run/hp-power-switch.pid
WATCH=/usr/local/bin/hp-powerwatch
mkdir -p /var/db/xegfx
ts(){ date '+%F %T'; }
log(){ echo "[$(ts)] $*" >> "$LOG"; }

# ---------------- profiles ----------------
# gt_min boost_us hold_ms boost_mhz | battery only: lpm (pmset -b lowpowermode) lessbright (pmset -b lessbright) | epp
AC_PROFILE="1800 0 300 1800"
profile_batt() {
  case "$1" in
    performance) echo "1800 0 300 1800 0 0 -1";;
    saver)       echo "800 4000 200 1600 0 1 192";;  # user: never Low Power Mode on battery
    *)           echo "1800 0 300 1800 0 0 128";;   # balanced (default): GPU same as AC (GT floor/boost change at a switch = ~1 s flicker), CPU EPP 0x80 on battery
  esac
}
profile_ac_epp() { echo 32; }   # all profiles: AC = EPP 32 on every core (faster ramp; 2026-12-15 user request). Old: -1 (XCPM 0x30, background cores 0xC8)
HPHWP_MIN_VERSION=112
RAMP_STEP=400      # MHz per step when lowering the GT floor
RAMP_SEC=1         # seconds between steps
REASSERT_SEC=30    # periodic check that nothing (boost restore, wake) undid the profile

sget(){ sysctl -n "$1" 2>/dev/null; }
sset(){ sysctl -w "$1=$2" >/dev/null 2>&1; }

# Race-free GT floor write (see header). Leaves boost_us=0; caller restores it.
set_floor() {
  cm_owned && return 0
  local want=$1 i=0
  sset debug.xegfxaccel_iop_xe_boost_us 0
  while [ "$(sget debug.xegfxaccel_iop_xe_boost_floor)" != "0" ] && [ $i -lt 40 ]; do
    sleep 0.05; i=$((i+1))
  done
  sset debug.xegfx_gt_min "$want"
  [ "$i" -ge 40 ] && log "warn: boost still active after 2 s, floor written anyway"
}

write_state() {
  local tmp="$STATE.tmp"
  { echo "time=$(ts)"; echo "source=$SRC"; echo "profile=$PROFILE"; echo "target_gt_min=$T_GT";
    echo "ramp_gt_min=$CUR_GT"; echo "boost_us=$T_BU hold_ms=$T_HOLD boost_mhz=$T_BM"
    echo "lpm_battery=$B_LPM lessbright_battery=$B_LB"
    echo "epp_target=$T_EPP epp_live=$(epp_live) (ac=$A_EPP battery=$B_EPP, -1 = XCPM/CPUFriend)"; } > "$tmp" 2>/dev/null && chmod 644 "$tmp" && mv -f "$tmp" "$STATE"
}

load_profile() {
  if cm_owned; then PROFILE=coremonitor; B_GT=0 B_BU=0 B_HOLD=0 B_BM=0 B_LPM=- B_LB=- B_EPP=-1 A_EPP=-1 A_GT=0 A_BU=0 A_HOLD=0 A_BM=0
    log "CoreMonitor helper owns CPU/GPU knobs: EPP, GT floor/boost and Low Power Mode left alone"; return; fi
  PROFILE=$(head -1 "$PROFILE_FILE" 2>/dev/null | tr -cd 'a-z')
  case "$PROFILE" in balanced|performance|saver) ;; *) PROFILE=balanced;; esac
  set -- $(profile_batt "$PROFILE"); B_GT=$1 B_BU=$2 B_HOLD=$3 B_BM=$4 B_LPM=$5 B_LB=$6 B_EPP=$7
  A_EPP=$(profile_ac_epp "$PROFILE")
  set -- $AC_PROFILE;                A_GT=$1 A_BU=$2 A_HOLD=$3 A_BM=$4
  # battery-side pmset knobs are applied by powerd itself at the switch (instant, native); only rewrite on change
  local cur
  cur=$(pmset -g custom | awk '/^Battery Power/{b=1;next} /^AC Power/{b=0} b&&$1=="lowpowermode"{print $2}')
  [ "$cur" != "$B_LPM" ] && pmset -b lowpowermode "$B_LPM" && log "pmset -b lowpowermode $B_LPM ($PROFILE)"
  cur=$(pmset -g custom | awk '/^Battery Power/{b=1;next} /^AC Power/{b=0} b&&$1=="lessbright"{print $2}')
  [ -n "$cur" ] && [ "$cur" != "$B_LB" ] && pmset -b lessbright "$B_LB" && log "pmset -b lessbright $B_LB ($PROFILE)"
  cur=$(pmset -g custom | awk '/^AC Power/{a=1;next} a&&$1=="lowpowermode"{print $2}')
  [ "$cur" != "0" ] && pmset -c lowpowermode 0
}

# ---- CPU EPP (ThinkBookHWPFix 1.1.2-hp only; see header) ----
hphwp_ok() {   # plain SYSCTL_INT read, no cross-call; absent on 1.1.1 (whose node is debug.arlhwp - never touched)
  local v; v=$(sget debug.hphwp.version); [ -n "$v" ] && [ "$v" -ge "$HPHWP_MIN_VERSION" ] 2>/dev/null
}
epp_live() { hphwp_ok && sget debug.hphwp.epp_override || echo "n/a"; }
apply_epp() {  # $1 = target (-1 or 0..255)
  cm_owned && return 0
  hphwp_ok || return 0
  local cur; cur=$(sget debug.hphwp.epp_override)
  if [ "$cur" != "$1" ]; then sset debug.hphwp.epp_override "$1"; log "epp_override $cur -> $(sget debug.hphwp.epp_override) ($SRC/$PROFILE)"; fi
}

# Begin a transition to source $1. AC: everything at once. Battery: floor ramps down in the loop.
# (CPU: powerd itself switches pmset lowpowermode per source; XCPM follows via machdep.xcpm.lpm_enabled.)
start_transition() {
  SRC=$1
  if [ "$SRC" = ac ]; then
    T_GT=$A_GT T_BU=$A_BU T_HOLD=$A_HOLD T_BM=$A_BM T_EPP=$A_EPP
  else
    T_GT=$B_GT T_BU=$B_BU T_HOLD=$B_HOLD T_BM=$B_BM T_EPP=$B_EPP
  fi
  apply_epp "$T_EPP"   # CPU first: instant, independent of the GPU floor ramp
  CUR_GT=$(sget debug.xegfx_gt_min); [ -z "$CUR_GT" ] && CUR_GT=$T_GT
  local saved; saved=$(sget debug.xegfxaccel_iop_xe_boost_floor)
  # a boost in flight means gt_min shows the boost clock; the real floor is what the boost will restore
  if [ -n "$saved" ] && [ "$saved" != 0 ]; then CUR_GT=$(( T_GT > CUR_GT ? T_GT : CUR_GT )); fi
  if cm_owned; then CUR_GT=$T_GT; RAMPING=0; write_state; log "power=$SRC (CoreMonitor helper applies its own profile)"; return; fi
  if [ "$CUR_GT" -le "$T_GT" ]; then CUR_GT=$T_GT; finish_step; else ramp_step; fi
  log "power=$SRC profile=$PROFILE lpm=$(sget machdep.xcpm.lpm_enabled) floor ${CUR_GT}->${T_GT}"
}
ramp_step() {   # one step down toward T_GT
  local next=$((CUR_GT - RAMP_STEP)); [ "$next" -lt "$T_GT" ] && next=$T_GT
  CUR_GT=$next
  if [ "$CUR_GT" -le "$T_GT" ]; then finish_step; else set_floor "$CUR_GT"; RAMPING=1; write_state; fi
}
finish_step() {
  if cm_owned; then RAMPING=0; write_state; return; fi
  set_floor "$T_GT"
  sset debug.xegfxaccel_iop_xe_boost_mhz "$T_BM"
  sset debug.xegfxaccel_iop_xe_boost_hold_ms "$T_HOLD"
  sset debug.xegfxaccel_iop_xe_boost_us "$T_BU"
  RAMPING=0; write_state
  log "power=$SRC applied gt_min=$(sget debug.xegfx_gt_min) boost_us=$(sget debug.xegfxaccel_iop_xe_boost_us) hold_ms=$(sget debug.xegfxaccel_iop_xe_boost_hold_ms) boost_mhz=$(sget debug.xegfxaccel_iop_xe_boost_mhz) lpm=$(sget machdep.xcpm.lpm_enabled)"
}
reassert() {
  cm_owned && return
  [ "$PROFILE" = coremonitor ] && { load_profile; start_transition "${SRC:-$(poll_source)}"; return; }   # flag removed without HUP
  [ -n "$T_EPP" ] && apply_epp "$T_EPP"
  [ "$RAMPING" = 1 ] && return
  [ "$(sget debug.xegfxaccel_iop_xe_boost_floor)" != "0" ] && return   # boost in flight: gt_min legitimately higher
  local g; g=$(sget debug.xegfx_gt_min)
  if [ -n "$g" ] && [ "$g" != "$T_GT" ]; then log "gt_min drifted $g -> $T_GT ($SRC)"; finish_step; fi
}

poll_source() { case "$(pmset -g ps | head -1)" in *"AC Power"*) echo ac;; *) echo batt;; esac; }

power_loop() {
  echo $$ > "$PIDFILE"
  RELOAD=0; trap 'RELOAD=1' HUP
  trap 'rm -f "$PIDFILE"; [ -n "$WPID" ] && kill "$WPID" 2>/dev/null; exit 0' TERM INT
  load_profile
  local fifo=/var/run/hp-powerwatch.fifo last_check=$SECONDS line src
  while :; do
    WPID=""
    if [ -x "$WATCH" ]; then
      rm -f "$fifo"; mkfifo -m 600 "$fifo"
      "$WATCH" > "$fifo" & WPID=$!
      exec 3< "$fifo"
      log "event mode: hp-powerwatch pid $WPID"
    else
      log "hp-powerwatch missing - polling pmset every 5 s"
    fi
    while :; do
      if [ -n "$WPID" ]; then
        if read -t "$RAMP_SEC" line <&3; then
          src=${line##* }; [ "$src" = ups ] && src=ac
          if [ "$src" = ac ] || [ "$src" = batt ]; then
            [ "$src" != "$SRC" ] && start_transition "$src"
          fi
          continue
        fi
        kill -0 "$WPID" 2>/dev/null || { log "hp-powerwatch exited - restarting"; exec 3<&-; sleep 1; break; }
      else
        sleep 5; src=$(poll_source); [ "$src" != "$SRC" ] && start_transition "$src"
      fi
      if [ "$RELOAD" = 1 ]; then RELOAD=0; load_profile; log "profile reloaded: $PROFILE"; start_transition "${SRC:-$(poll_source)}"; fi
      if [ "$RAMPING" = 1 ]; then ramp_step; continue; fi
      if [ $((SECONDS - last_check)) -ge "$REASSERT_SEC" ]; then last_check=$SECONDS; reassert; fi
    done
  done
}

# ---------------- boot part (unchanged) ----------------
for f in xemtl-ws-nowait xemtl-sync-app-surf; do
  : > "/private/tmp/$f"; chmod 644 "/private/tmp/$f"
done
chmod 1777 /Library/GPUBundles/xemtl/spvcache 2>/dev/null
log "flags: $(ls /private/tmp | grep -E '^xemtl-(ws-nowait|sync-app-surf)$' | tr '\n' ' ') spvcache=$(stat -f %Lp /Library/GPUBundles/xemtl/spvcache)"
# System sleep follows the boot entry: only an XeGfx boot (which has the GPU suspend/resume layer) may sleep, and
# only after `sleep-mode.sh on` created the flag. GOP/SAFE boots keep sleep disabled (nothing could resume the GPU).
sleep_policy() {
  if [ "$1" = xe ] && [ -f /var/db/xegfx/sleep-enabled ]; then pmset -a disablesleep 0; else pmset -a disablesleep 1; fi
  log "sleep policy ($1): $(pmset -g | awk '/SleepDisabled/{print "SleepDisabled="$2}')"
}
pmset -a disablesleep 1    # until XeGfx proves it is up
for i in $(seq 1 90); do
  if [ -n "$(sget debug.xegfxaccel_iop_xe_boost_mhz)" ]; then
    sleep_policy xe
    log "boot gt=$(sget debug.xegfx_gt | head -1)"
    power_loop   # never returns
    exit 0
  fi
  sleep 1
done
log "XeGfxAccel not loaded (GOP boot?) - GPU policy skipped"
sleep_policy gop
# GOP boot: still keep the CPU side of the profile (pmset battery LPM / lessbright) and set EPP once for the
# current source (no event loop here: a later AC/battery switch is not followed on GOP/SAFE boots).
load_profile
SRC=$(poll_source); if [ "$SRC" = ac ]; then T_EPP=$A_EPP; else T_EPP=$B_EPP; fi; apply_epp "$T_EPP"
exit 0
