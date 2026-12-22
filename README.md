# HP Monitor for macOS

A menu-bar and window system monitor for an **HP ProBook 4 G1i (Intel Arrow Lake, Arc 140T) OpenCore hackintosh**.
The app is called **HP** (formerly *CoreMonitor*). Bundle id `local.hp.CoreMonitor`, version 2.1.0.

## Features

- Menu-bar item with live CPU load per cluster (P-cores / E-cores / LP E-cores), frequency, package power,
  temperature, fan, battery and GPU.
- Main window in a card layout (opened from Applications, or from the menu bar with **Open HP…**).
- Power and thermal state, plus AC/battery performance profiles (CPU EPP, power limits, GPU frequency floor/boost),
  applied through a small privileged helper (`local.hp.coremonitor.helper`).
- **HP 5MP HD** virtual camera: a CoreMediaIO system extension that crops, scales, sharpens and denoises the built-in
  HP webcam feed. Its controls are in the **Camera…** window.

## Changes

- **2.1.0** (app build 10, camera extension 2.1.0 build 14): main window redesigned with shorter labels and four switch
  tiles (Auto profile, GPU clamp fix, Low Power on AC, Low Power on battery). Helper unchanged (1.1.1). This is the
  installed build; the new window has no recorded visual or functional check.
- **2.0.1**: fixes the camera extension's idle busy loop. The CPU saving has no recorded measurement.

sha256 of the 2.1.0 build:

| file | sha256 |
|---|---|
| main binary (`CoreMonitor`) | `fdd757e06d72459cb8cab071e4e6ac94fc30ba033e888b8793bbd517561f8c11` |
| privileged helper | `a6d0b3c27509ed912422129d70e0a9d33a73453e6cf89b71c8c8a968a27f8d3b` |
| camera extension | `f13a54394920fef9966af4073700db189941375be3c0fceb6f460116ef923844` |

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
./build.sh            # produces ./HP.app (ad-hoc signed)
shasum -a 256 -c SHA256SUMS
```

The build is reproducible: the main binary and the helper should match `SHA256SUMS`.

## Install

```sh
sudo bash install.sh
```

`install.sh` checks `SHA256SUMS`, backs up any existing app, helper and settings to
`/Library/Application Support/CoreMonitor/backup/`, installs `/Applications/HP.app`, installs and starts the helper,
pins the helper so only this exact app build (by cdhash) can talk to it, and activates the camera extension.

It upgrades from helper 1.1.1. On a first install there is no helper yet, so run `sudo FORCE=1 bash install.sh`.

The prebuilt `HP-2.0.0.zip` in Releases is the older 2.0.0 and does not match this branch's `SHA256SUMS`, so
`install.sh` rejects it; build 2.1.0 from source. To install the 2.0.0 zip, use the `v2.0.0` tag's scripts and unzip it
next to its `install.sh` and `SHA256SUMS`. It is ad-hoc signed and not notarized, so either right-click **Open** the first time or run
`xattr -dr com.apple.quarantine HP.app`.

## Rollback

```sh
sudo bash rollback.sh
```

This restores the newest backup that `install.sh` made (the previous CoreMonitor app and helper). After a first
install there is nothing to roll back to. To remove the app, delete `/Applications/HP.app`, then run
`sudo launchctl bootout system/local.hp.coremonitor.helper` and delete
`/Library/PrivilegedHelperTools/local.hp.coremonitor.helper` and `/Library/LaunchDaemons/local.hp.coremonitor.helper.plist`.

## Layout

```
src/app/      menu-bar app (Swift + a little C for IOReport/sysctl)
src/helper/   privileged helper (C) and its LaunchDaemon plist
src/camera/   HP 5MP HD virtual camera system extension + host-side code
src/tune/     companion xegfx-hp-tune.sh and its diff
tools/        make-icon.swift (draws AppIcon)
```

## Notes

The "hp" app icon is an unofficial rendering made for this project. HP is a trademark of HP Inc.; this project is
not affiliated with or endorsed by HP Inc.

License: MIT (see `LICENSE`).
