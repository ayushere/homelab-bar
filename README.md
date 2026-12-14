<p align="center"><img src="Resources/AppIcon.svg" width="128" alt="HomelabBar icon"></p>

# HomelabBar

A macOS menu bar app for your homelab, in the spirit of [Stats](https://github.com/exelban/stats):
CPU, RAM, storage, CPU temperature, power draw and GPU stats for every Proxmox node, VM, container,
Raspberry Pi and Linux box you own — plus whether each one is on your Tailscale network.

Nothing is installed on your servers. HomelabBar connects with your SSH key, pipes a small POSIX
`sh` script to each host (`ssh host sh -s`), and reads the JSON it prints.

## What it shows

- **Systems, VMs, LXCs** — Proxmox guests are discovered automatically; pick which to show in Settings.
- **Per machine:** CPU %, RAM, CPU temperature, CPU package power (Intel RAPL), uptime, disks.
- **GPUs:** AMD (amdgpu sysfs) and NVIDIA (`nvidia-smi`): load, VRAM, temperature, power.
- **VMs** show their Proxmox host's CPU temperature (VMs have no sensors of their own).
- **Tailscale:** a badge per machine — on the tailnet (online/offline), reachable through a subnet route, or not on it.
- **Menu bar:** two compact lines (CPU and temp of a chosen host, GPU load, total watts) and a `!` when a host is down.

Watts are CPU package + GPU board power, not wall power.

## Requirements

- macOS 14 or later. Building from source needs Xcode 16+ (Swift 6); the DMG needs nothing.
- Key-based SSH from your Mac to each host (`ssh-copy-id user@host`). Passwords are never used.
- **Proxmox nodes: SSH as `root`.** The guest list comes from `pvesh`, which needs root; root also
  lets HomelabBar read CPU power counters.
- Linux hosts: any user works. CPU power needs root, or the udev rule below.
- Optional: [Tailscale](https://tailscale.com) on the Mac for the tailnet badges.

## Install

**Download:** grab `HomelabBar-<version>.dmg` from [Releases](https://github.com/ayushere/homelab-bar/releases),
open it and drag HomelabBar to Applications. Works on Apple Silicon and Intel Macs.

The app isn't notarized by Apple (it's ad-hoc signed), so macOS blocks the first launch:

1. Open HomelabBar once; macOS says it can't verify the developer. Click **Done**.
2. Open **System Settings › Privacy & Security**, scroll down and click **Open Anyway** next to HomelabBar.

Or in Terminal: `xattr -dr com.apple.quarantine /Applications/HomelabBar.app`

**Build from source:**

```sh
git clone https://github.com/ayushere/homelab-bar && cd homelab-bar
./build.sh              # builds, installs /Applications/HomelabBar.app and opens it
./release.sh 1.0.0      # universal DMG in build/
```

Click the menu bar icon → **Settings… → Hosts → +**, enter a name and `user@host`, press
**Test connection**, then **Add host**. Proxmox nodes list their VMs and containers right away.

## Power readings for non-root users

Intel RAPL counters are root-only by default. To let one user read them (group-only on purpose:
world-readable RAPL is a side channel, CVE-2020-8694):

```sh
echo 'ACTION=="add|change", SUBSYSTEM=="powercap", KERNEL=="intel-rapl:0", RUN+="/bin/sh -c '"'"'chgrp YOURUSER /sys%p/energy_uj && chmod 0440 /sys%p/energy_uj'"'"'"' \
  | sudo tee /etc/udev/rules.d/99-homelabbar-rapl.rules
sudo udevadm trigger --action=change --subsystem-match=powercap
```

## Config

Hosts live in `~/.config/homelab-bar/hosts.json` (Settings edits it for you):

```json
[
  { "name": "pve", "ssh": "root@pve.local", "web": "https://pve.local:8006", "hiddenGuests": [105] },
  { "name": "pi",  "ssh": "pi@raspberrypi.local" }
]
```

## Troubleshooting

```sh
/Applications/HomelabBar.app/Contents/MacOS/HomelabBar --check
```

polls every host once and prints what it got, how hosts are grouped, and their Tailscale status.
`swift test` runs the unit tests.

## Security notes

- The app holds an SSH session per host (multiplexed, `ControlPersist` 120 s) and polls every few seconds.
- To limit what its key can do, give it a dedicated key and pin it in `authorized_keys` with
  `restrict,command="..."`.
- SSH targets are validated (and passed after `--`) so a host entry can't smuggle in ssh options;
  web UI links must be http(s).
- New hosts are trusted on first connect (`StrictHostKeyChecking=accept-new`, like `known_hosts` TOFU);
  a changed host key is still refused.

## License

MIT © 2026 [kextcache.com](https://kextcache.com)
