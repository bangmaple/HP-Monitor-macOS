# HP Monitor for macOS

A menu-bar and window system monitor for an **HP ProBook 4 G1i (Intel Arrow Lake, Arc 140T) OpenCore hackintosh**.
The app is called **HP** (formerly *CoreMonitor*). Bundle id `local.hp.CoreMonitor`, version 2.2.0.

**Status: 2.2.0 is installed on the HP** (main binary and helper checked by hash).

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

- **2.2.0** (app build 11): new window with 12 pages, history up to 6 hours, alerts, requested against in-use values,
  Undo for a profile change, and a hardware read-back after saving. `rollback.sh` works again: the 2.1.0 script looked
  for `CoreMonitor.app` and always stopped after an HP.app upgrade. The helper (1.1.1), the camera extension (2.1.0
  build 14) and the profile defaults are unchanged.
- **2.1.0** (app build 10): main window redesigned with four switch tiles.
- **2.0.1**: fixes the camera extension's idle busy loop. The CPU saving has no recorded measurement.

sha256 of the 2.2.0 build:

| file | sha256 |
|---|---|
| main binary (`CoreMonitor`) | `963c005459c4c5ffe54e504c58c015abbbf19abdcd31924006db26da0784722f` |
| privileged helper | `a6d0b3c27509ed912422129d70e0a9d33a73453e6cf89b71c8c8a968a27f8d3b` |
| camera extension | `f13a54394920fef9966af4073700db189941375be3c0fceb6f460116ef923844` |

App cdhash: `cd5b4fb7b601bb0fd56fce136f86302766c9d431`

### What is tested

- Two builds are identical. `test.sh` passes: 45 checks plus the filter that refuses `debug.arlhwp*` names.
- Every page was rendered offscreen in light and dark, at full size and at 560 x 440.
- Install, second install, rollback and a damaged kit were run on a copy, with `launchctl`, `pkill` and `sudo` replaced
  by stubs. Rollback gave back 2.1.0 exactly.
- CPU cost, 15 to 20 s samples on this laptop, in percent of one core:

| | 2.1.0 | 2.2.0 |
|---|---|---|
| sampling, window hidden | 0.29 | 0.12 |
| sampling, window visible | 0.29 | 0.49 (it reads more) |
| Overview redrawn once a second, offscreen | 90 | 2.7 |

  The offscreen figure forces a full redraw, so it compares the two versions but is not the cost in daily use.

Not tested, because it needs the installed app: every control that writes, the helper connection, the camera controls,
notifications, keyboard focus, hover on charts, and CPU use with the real window.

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
`/Library/Application Support/CoreMonitor/backup/pre-2.2.0-<time>/`, replaces `/Applications/HP.app`, allows only this
app build (by cdhash) to use the helper, restarts the helper and opens the app. Saved profiles are kept. Running it
again keeps the first backup.

**BD PROCHOT:** restarting the helper applies the saved profile again. If that profile disables BD PROCHOT, it is
switched off again even if the temperature guard had turned it back on. The guard stays armed at its limit (95 °C).
`rollback.sh` restarts the helper too, so the same applies.

Then check:

1. The System page shows version 2.2.0 (11) and "Privileged helper" with version 1.1.1.
2. Performance shows your saved profiles under "Requested and in use".
3. Save a small change to the active profile, read the result line, then press Undo.
4. Camera shows its settings after a few seconds.

On a first install there is no helper yet: run `sudo FORCE=1 bash install.sh`.

## Rollback

```sh
sudo bash rollback.sh
```

It restores the newest complete `pre-2.2.0-*` backup: app, helper and client requirement. It stops without changes if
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
tests/        unit checks, run by test.sh
```

## Notes

Colours, radii and chart tokens follow the published shadcn/ui theme (ui.shadcn.com/docs/theming). No shadcn code is used.

The "hp" app icon is an unofficial rendering made for this project. HP is a trademark of HP Inc.; this project is
not affiliated with or endorsed by HP Inc.

License: MIT (see `LICENSE`).
