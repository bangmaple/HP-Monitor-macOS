# HP Monitor for macOS

A menu-bar and window system monitor for an **HP ProBook 4 G1i (Intel Arrow Lake, Arc 140T) OpenCore hackintosh**.
The app is called **HP** (formerly *CoreMonitor*). Bundle id `local.hp.CoreMonitor`, version 2.2.1.

**Status: 2.2.1 is only staged. The HP runs 2.2.0.** 2.2.1 has not been installed or tried with a real charger.

## Features

One window with a sidebar, plus the menu-bar item and its popover. Light and dark follow the system or a setting.

| page | what it does |
|---|---|
| Overview | load of all 16 cores, what limits the CPU now, AC or battery preset, four switches, history |
| Processor | load and clock per core and cluster, power, limit reasons, history |
| Graphics | load, clock, temperature, power, memory, 100 MHz clamp state and fix |
| Cooling | temperatures, fan speed and target, driver report. Readings only |
| Battery | charge, power, health, cycles, Low Power Mode switches |
| Memory and disk | memory, swap, pressure, free space, disk traffic |
| Network | traffic and totals per interface |
| Processes | top 20 by CPU or memory. Readings only |
| Performance | requested against in-use values, profile editor, hardware registers |
| Camera | all controls of the HP 5MP HD virtual camera |
| System | uptime, sleep and wake, what keeps the Mac awake, loaded drivers |
| Settings | menu-bar style, appearance, launch at login, alerts (all off by default) |

Cmd-1 to Cmd-9 open the first nine pages, Cmd-comma opens Settings. History is kept in memory for 6 hours. A reading
that is missing shows as "unavailable".

Left out on purpose:

- **Fan control.** The embedded controller ignores speed writes, and in testing its second table was not faster.
- **Charge limit.** AlDente Pro already sets it; two limiters would fight.
- **Quitting processes.** Activity Monitor does it.
- **A switch for `debug.hphwp.epp_valid`.** That driver fix is not installed or tested.

### Two settings that have no effect right now

- **CPU EPP.** The profile's value is written per core, but the cores follow the package-wide value set by macOS (48).
  The app shows both and says the request is not in effect.
- **Full turbo range on every core.** It only raises a per-core maximum that the cores ignore, and the package-wide
  maximum is already full. The app says so next to the switch.

## Changes

- **2.2.1** (app build 12, helper 1.1.2): after a plug-in the helper raises PL1/PL2 to the AC profile at once instead of
  after 2 s, and does less when idle. Details under "Charger changes" and "Idle cost". Camera extension, profile
  defaults and window design are unchanged.
- **2.2.0** (app build 11): new window with 12 pages, history up to 6 hours, alerts, requested against in-use values,
  Undo for a profile change, and a hardware read-back after saving. `rollback.sh` works again: the 2.1.0 script looked
  for `CoreMonitor.app` and always stopped after an HP.app upgrade. The helper (1.1.1), the camera extension (2.1.0
  build 14) and the profile defaults are unchanged.
- **2.1.0** (app build 10): main window redesigned with four switch tiles.
- **2.0.1**: fixes the camera extension's idle busy loop. The CPU saving has no recorded measurement.

sha256 of the 2.2.1 build:

| file | sha256 |
|---|---|
| main binary (`CoreMonitor`) | `1e63f035338b3b2924d13c707c9940a626b5c0064dd25593a43083aa61d69c85` |
| privileged helper 1.1.2 | `21254b5bf6233cd98cdc1968f6bc8f8f2bb3161e6db177d675e734a1ac168126` |
| camera extension (unchanged) | `f13a54394920fef9966af4073700db189941375be3c0fceb6f460116ef923844` |

App cdhash: `7a076d7e0a665792ac9c3f463c998fffb6792b4c`

### Charger changes

Helper 1.1.0 applied a profile the moment the power source changed. 1.1.1 (2026-12-17) added a 2 s wait, because at one
unplug it had lowered the GPU floor in the middle of the slowdown. The wait was put on both directions, so a plug-in kept
the battery profile's 45/65 W for about 2.2 s.

| | 1.1.1 | 1.1.2 |
|---|---|---|
| plug in: PL1/PL2 that go up | after 2 s | at once |
| plug in: everything else in the AC profile | after 2 s | after 2 s |
| unplug: battery profile | after 2 s, GPU floor 10 s later | the same |
| out and back in within 2 s | nothing written | nothing written |
| in and out within 2 s | nothing written | limits go up, and down again 2 s after the last change |

- "At once" means when macOS reports the charger, not when the plug goes in.
- The early step writes only PL1 and PL2, only upwards, and only when macOS reports AC power for certain.
- It never writes BD PROCHOT. The 95 °C guard is in ThinkBookHWPFix and is not changed. A guard trip on battery still
  stays in force after a plug-in.
- **This is not claimed to fix the 2-3 s GPU slowdown on plug and unplug.** No measurement links the two.
- The kill switch still works: with `/Library/Application Support/CoreMonitor/no-debounce` present, the whole profile is
  applied at once in both directions, as in 1.1.0.

### Idle cost

- The helper rewrote `/var/run/coremonitor-helper.state` every 15 s. It now writes only when the content changed. CPU per
  15 s check, against a fake kernel: 121-131 us before, 2.6-3.0 us after. The installed helper already used only about
  0.01% of one core, so this mostly saves file writes.
- On every power-source notification, battery percentage included, the app started `pmset` twice and called the helper,
  also with nothing on screen. It now does that once, when the window or popover is next opened.
- The installed 2.2.0 app used about 0.3-0.4% of one core. Most of that is the menu-bar sampling every 2 s, which is unchanged.

Left alone, because each is a trade-off:

- the menu-bar interval of 2 s
- the camera code's check once a second; it also detects stalls and stops the camera when idle
- the helper's 15 s check, which repairs values the firmware changed
- the second SMC call per sensor that asks for its data type each time
- the 2 s wait starts again at every notification, so a charger with a bad contact can postpone the change

### What is tested

- Two builds are identical. `test.sh` passes: 37 helper checks (plug, unplug, short plug, short unplug, rapid toggling,
  unknown source, control off, refused writes, BD PROCHOT guard, saved profiles, Undo, state file, kill switch), 49 app
  checks and the name filter. The helper tests run the real helper code against a fake kernel and power source.
- The same 37 checks against the 1.1.1 logic: 7 fail, which are the behaviours changed here. Two of them are saving a profile
  and Undo during the 2 s after a plug-in: 1.1.1 kept applying the battery profile then.
- Install, second install and rollback were run on a copy, with `launchctl`, `pkill`, `sudo` and `open` replaced by stubs.

Not tested: a real charger change with this helper, the installed app and its helper connection, and idle CPU of the new
app and helper on the machine.

## Requirements

- macOS 14 or later, Intel (x86_64).
- Built for the HP ProBook 4 G1i hackintosh. The live CPU/GPU readouts and profiles rely on that machine's companion
  kexts and their `debug.*` sysctls (`debug.hphwp.*`, `debug.xegfx_gt*`, `debug.xegfxaccel_iop_xe_boost_*`,
  `debug.hpfan.status`). On other machines those sections stay empty and the helper writes nothing.
- `src/tune/xegfx-hp-tune.sh` is the companion boot/power-policy script. It is optional, and it leaves the CPU/GPU
  controls alone while the helper owns them.

## Build

Command Line Tools are enough (no Xcode):

```sh
bash build.sh         # makes ./HP.app (ad-hoc signed)
shasum -a 256 -c SHA256SUMS
bash test.sh          # unit checks; opens no window and changes nothing
```

Offscreen images: `HP.app/Contents/MacOS/CoreMonitor --render-all <folder> [dark] [small]`. With `assume-helper` the
images show the built-in default profiles, not the saved ones.

## Install

```sh
sudo bash install.sh
```

It checks `SHA256SUMS` and the signature, saves the current app, helper and settings to
`/Library/Application Support/CoreMonitor/backup/pre-2.2.1-<time>/`, replaces `/Applications/HP.app`, allows only this
app build (by cdhash) to use the helper, replaces and restarts the helper and opens the app. Saved profiles are kept. Running it
again keeps the first backup.

**BD PROCHOT:** restarting the helper applies the saved profile again. If that profile disables BD PROCHOT, it is
switched off again even if the temperature guard had turned it back on. The guard stays armed at its limit (95 °C).
`rollback.sh` restarts the helper too, so the same applies.

Then check:

1. The System page shows version 2.2.1 (12) and "Privileged helper" with version 1.1.2.
2. On battery for at least 20 s, plug the charger in. `tail -5 /Library/Logs/CoreMonitor/helper.log` should show
   `plugged in, limits raised at once: mmio_pl1 45->1024 msr_pl1 45->1024 mmio_pl2 65->1024`, and about 2 s later a
   `power=AC` line.
3. Unplug. About 2 s later there is one `power=battery` line with `1024->45` and `1024->65`, and about 11 s after that a
   `floor hold over` line.
4. Plug in and pull out again within a second. The log ends with a `power=battery` line.
5. Performance shows your saved profiles. Save a small change, then press Undo.

On a first install there is no helper yet: run `sudo FORCE=1 bash install.sh`.

## Rollback

```sh
sudo bash rollback.sh
```

It restores the newest complete `pre-2.2.1-*` backup: app, helper and client requirement. It stops without changes if
the saved app and client requirement do not belong together. Profiles are left as they are.

To remove the app: delete `/Applications/HP.app`, run `sudo launchctl bootout system/local.hp.coremonitor.helper`, then
delete `/Library/PrivilegedHelperTools/local.hp.coremonitor.helper` and
`/Library/LaunchDaemons/local.hp.coremonitor.helper.plist`.

## Layout

```
src/app/      menu-bar app (Swift + a little C for IOReport/sysctl)
src/helper/   privileged helper (C) and its LaunchDaemon plist
src/camera/   HP 5MP HD virtual camera system extension + host-side code
src/tune/     companion xegfx-hp-tune.sh and its diff
tools/        make-icon.swift (draws AppIcon)
tests/        unit checks and helper power-source tests, run by test.sh
```

## Notes

Colours, radii and chart tokens follow the published shadcn/ui theme (ui.shadcn.com/docs/theming). No shadcn code is used.

The "hp" app icon is an unofficial rendering made for this project. HP is a trademark of HP Inc.; this project is
not affiliated with or endorsed by HP Inc.

License: MIT (see `LICENSE`).
