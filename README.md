# proxmox-cups-lxc

**One script on your Proxmox VE host: a small Debian LXC container running CUPS + Avahi, with a USB printer passed through to it.**
iPhones, iPads and Macs on your LAN then find the printer over AirPrint without any driver on the client.

```
iPhone / iPad / Mac ──AirPrint (IPP + mDNS)──▶ LXC "printserver" (CUPS, Avahi, driver)
                                                     │  /dev/bus/usb (bind mount + udev rule)
Proxmox VE host ◀────────────── USB ─────────────── printer
```

- **Unprivileged container** (1 core, 512 MiB, 4 GiB, starts on boot, Debian 12/13).
- **Any USB printer**: it's detected on the host and the driver is picked by vendor (see [Drivers](#drivers)).
- **Survives the printer being power-cycled**: the whole `/dev/bus/usb` is bind-mounted and a udev rule hands *only the printer* to the container. A single device node wouldn't work, because its number changes every time the printer is power-cycled. CUPS's usb backend opens the printer fresh for every job, so it finds the new node. (The experimental `ipp-usb` path needs a watchdog for this, see [Drivers](#drivers).)
- **Secure defaults**: CUPS only accepts jobs from the local network, and the admin pages aren't reachable from the network.
- **`--dry-run`** prints every command and file it would run or write on the host, plus a summary of the setup inside the container, and changes nothing.
- Checks itself at the end: services, queue, and the AirPrint record on Bonjour.

## Requirements

- Proxmox VE 8 or 9, root shell on the host.
- The printer plugged into the **Proxmox host** by USB and powered on (`lsusb` shows it).
- Internet access from the container (Debian packages).
- The container must be on the same L2 network as your phones (a bridge like `vmbr0`), because Bonjour/mDNS doesn't cross routers.

## Quick start

On the Proxmox host (Shell in the web UI, or SSH):

```bash
curl -fsSLO https://raw.githubusercontent.com/konraddzbik/proxmox-cups-lxc/v0.1.0/cups-lxc.sh
less cups-lxc.sh                 # read it: it runs as root on your hypervisor
bash cups-lxc.sh --dry-run       # what it would do
bash cups-lxc.sh                 # interactive: Defaults or Advanced
```

Non-interactive:

```bash
bash cups-lxc.sh --yes --hostname printserver --printer 04f9:0054 --ip 192.168.0.6/24 --gw 192.168.0.1
```

The script asks before it changes anything. When there's no terminal it refuses to run without `--yes`.
At the end it prints the container's address. **Reserve that address on your router** (DHCP reservation for the container's MAC) and **add the container to your backup job**.

> **Moving from a Raspberry Pi print server?** Turn the Pi off first, or give the container another `--hostname`.
> Two hosts with the same name on Bonjour make Avahi rename one of them (`printserver-2`).

## Options

| Flag | Default | |
|---|---|---|
| `--ctid N` | next free id | container id |
| `--hostname NAME` | `printserver` | also the name in AirPrint: `<queue> @ <hostname>` |
| `--storage NAME` | `local-lvm`, `local-zfs` or the first storage for container disks | root disk |
| `--template-storage NAME` | `local` | where the template is stored |
| `--template FILE` | newest `debian-12/13-standard` | |
| `--bridge NAME` / `--vlan TAG` | `vmbr0` / none | |
| `--ip dhcp\|CIDR` / `--gw ADDR` | `dhcp` | a static IP needs `--gw` |
| `--cores` / `--memory` / `--disk` | `1` / `512` MiB / `4` GiB | |
| `--ssh-key FILE` | none | root's authorized keys; without it use `pct enter <id>` |
| `--printer VID:PID` | the only printer found, or a choice | as in `lsusb`, e.g. `04f9:0054` |
| `--queue NAME` | from the model (`HL-1110`) | CUPS queue name |
| `--driver NAME` | `auto` | see [Drivers](#drivers) |
| `--model NAME` | `auto` | `everywhere`, or a PPD from `lpinfo -m` |
| `--paper SIZE` | `A4` | |
| `--network-access local\|any` | `local` | `any` accepts jobs from every network the container can reach |
| `--remote-admin no\|yes` | `no` | AirPrint doesn't need it |
| `--existing --ctid N` | | redo passthrough + CUPS setup in an existing container |
| `--dry-run`, `-y/--yes` | | |

The value flags can also be set as `CUPS_LXC_*` environment variables (`CUPS_LXC_CTID`, `CUPS_LXC_HOSTNAME`, `CUPS_LXC_PRINTER`, `CUPS_LXC_DRIVER`, …: the flag name in capitals, `-` → `_`). A flag wins over the variable. The prefix keeps an unrelated `PRINTER` or `IP` in root's environment from leaking in.

## Drivers

`--driver auto` picks a driver from the USB vendor:

| Printer | Driver | Debian package |
|---|---|---|
| Speaks **only IPP-over-USB** (USB interface protocol 4, no classic printer interface) | `ipp-usb` → IPP Everywhere, driverless | `ipp-usb` |
| Brother (`04f9`) | `brlaser` | `printer-driver-brlaser` |
| HP (`03f0`) | `hpcups` | `printer-driver-hpcups` |
| Samsung (`04e8`) | `splix` | `printer-driver-splix` |
| anything else | `gutenprint` | `printer-driver-gutenprint` |

Many newer printers offer IPP-over-USB *and* a classic interface. Then the classic interface wins, because CUPS's usb backend copes with the printer being replugged and ipp-usb doesn't (see below). Pass `--driver ipp-usb` to force driverless.

With a classic driver the model is matched against `lpinfo -m`. If nothing matches, the script stops and tells you to choose with `--driver`/`--model`, then re-run with `--existing --ctid N`.

The `ipp-usb` path is **experimental**. udev and hotplug events don't reach a container, so ipp-usb runs as a plain service and a timer restarts it every 30 s if its port is gone (after the printer was power-cycled). The first job after a power cycle can therefore wait up to half a minute. Reports welcome.

**Status:** early version. The container side (CUPS + Avahi + a driver, one shared queue advertised over AirPrint) started as [printserver.local](https://github.com/konraddzbik/printserver.local), the same setup for a Raspberry Pi, and was carried over to an LXC container. The script is covered by hermetic tests (stubbed Proxmox and CUPS). Please open an issue with your PVE version and printer, whether it works or not.

## What it changes on the host

Exactly these, and `--dry-run` shows them before anything happens:

1. Downloads the Debian template (`pveam download`) if it isn't there yet.
2. Creates the container (`pct create … --unprivileged 1 --features nesting=1 --onboot 1`).
3. `/etc/udev/rules.d/70-cups-lxc-<ctid>.rules`: the printer's device node gets owner *container root* (host uid 100000) and group *container lp* (100007), mode `0660`.
4. Two lines in `/etc/pve/lxc/<ctid>.conf`:
   ```
   lxc.cgroup2.devices.allow: c 189:* rwm
   lxc.mount.entry: /dev/bus/usb dev/bus/usb none bind,optional,create=dir
   ```

**Security note:** the cgroup rule allows the container to open USB device nodes in general. File permissions decide which ones it actually can: write access only to the printer (via the udev rule), and read-only access to nodes the host leaves world-readable (the usual `0664`), so the container can read other devices' descriptors but can't drive them. If that's too broad for you, don't run this on a host with sensitive USB devices.

The lines are inserted into the container's main section, never into a `[snapshot]` or `[pve:pending]` section.
A container with a custom `lxc.idmap` needs `CUPS_LXC_ROOT_UID=<host uid of its root>`. With `--existing`, a privileged container (no `unprivileged: 1` in its config) is detected and the printer goes to host `root:lp`.

## Uninstall

```bash
pct stop <ctid> && pct destroy <ctid>
rm /etc/udev/rules.d/70-cups-lxc-<ctid>.rules && udevadm control --reload
```

## Troubleshooting

| Symptom | Check |
|---|---|
| Setup failed half-way | the container already exists: fix the cause and re-run with `--existing --ctid <id>` (same printer/driver flags) instead of creating another one. |
| "CUPS can't see the printer" | in the container: `lsusb` shows it? `ls -l /dev/bus/usb/*/*` shows the printer's node as `root lp`? If it's `nobody nogroup`, the udev rule didn't apply: on the host `udevadm trigger`, or unplug and replug. |
| Printer doesn't show up on the iPhone | phone on the same network/VLAN as the bridge? Another host with the same name? `avahi-browse -rt _ipp._tcp` in the container. |
| avahi-daemon doesn't start | the script comments out `rlimit-nproc` in `/etc/avahi/avahi-daemon.conf`. Check `journalctl -u avahi-daemon`. |
| Jobs stuck | `/var/log/cups/error_log` in the container. A printer that went to sleep is usually back after a power cycle; the bind mount follows it. |

## Development

```bash
tests/run.sh        # hermetic: stubs for pct/pveam/pvesh/pvesm/udevadm and a fake /sys; needs bash 4+
shellcheck -x cups-lxc.sh tests/run.sh
```

CI runs both on every push. The script is a single file on purpose, so it can be downloaded and read before it's run.

Written in the spirit of the Proxmox VE community helper scripts, but an independent project.

## License

[MIT](LICENSE)
