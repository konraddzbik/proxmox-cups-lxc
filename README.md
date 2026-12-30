<div align="center">

# 🖨️ proxmox-cups-lxc

**Turn any USB printer into an AirPrint printer, with one command on your Proxmox host.**

iPhones, iPads and Macs find it on their own. No drivers, no app, no Raspberry Pi.

[![lint](https://github.com/konraddzbik/proxmox-cups-lxc/actions/workflows/lint.yml/badge.svg)](https://github.com/konraddzbik/proxmox-cups-lxc/actions/workflows/lint.yml)
[![release](https://img.shields.io/github/v/release/konraddzbik/proxmox-cups-lxc?color=blue)](https://github.com/konraddzbik/proxmox-cups-lxc/releases/latest)
![Proxmox VE 8 | 9](https://img.shields.io/badge/Proxmox%20VE-8%20%7C%209-E57000?logo=proxmox&logoColor=white)
![Debian 12 | 13](https://img.shields.io/badge/Debian-12%20%7C%2013-A81D33?logo=debian&logoColor=white)
[![license](https://img.shields.io/github/license/konraddzbik/proxmox-cups-lxc)](LICENSE)

[Install](#-install) · [Admin page](#-admin-page) · [Options](#%EF%B8%8F-options) · [Security](#security) · [Troubleshooting](#-troubleshooting)

<img src=".github/demo.svg" width="860" alt="Example run: the script shows its plan, sets up a Brother HL-1110 and checks the result">

</div>

```mermaid
flowchart LR
    A["📱 iPhone · iPad · Mac"] -- "AirPrint<br/>(IPP / IPPS + Bonjour)" --> B
    subgraph PVE["Proxmox VE host"]
        B["📦 Debian LXC<br/>CUPS + Avahi + driver"]
    end
    B -- "USB passthrough" --> C["🖨️ USB printer"]
```

- 📦 **Small**: an unprivileged container with 1 core, 512 MiB RAM and a 4 GiB disk that starts on boot.
- 🔍 **Detects the printer** and picks the driver: Brother, HP, Samsung, and most others through Gutenprint.
- 🔌 **Survives power cycles**: turn the printer off and on, and it keeps working.
- 🔒 **Closed by default**: only your local network can print, the admin pages are shut, printed documents are deleted, security updates install themselves.
- 👀 **No surprises**: `--dry-run` shows every change to the host first, and the script checks its own work at the end.
- ✅ **Tried on real hardware**: a full install on a Proxmox host with a Brother USB printer.

## 🚀 Install

Plug the printer into the **Proxmox host**, turn it on, and open the host's **Shell** in the web UI:

```bash
bash -c "$(curl -fsSL https://github.com/konraddzbik/proxmox-cups-lxc/releases/latest/download/cups-lxc.sh)"
```

Choose **Defaults**, confirm, wait a few minutes. The printer then shows up in the print dialog of your phone. ✅

<details>
<summary><b>Prefer to read and verify it first?</b> (it runs as root on your hypervisor, so that's a good idea)</summary>

```bash
base=https://github.com/konraddzbik/proxmox-cups-lxc/releases/latest/download
curl -fsSLO $base/cups-lxc.sh -fsSLO $base/SHA256SUMS
sha256sum -c SHA256SUMS          # the download is complete and unchanged
less cups-lxc.sh                 # read it
bash cups-lxc.sh --dry-run       # see what it would do, change nothing
bash cups-lxc.sh                 # do it
```

The checksum comes from the same place as the script, so it proves an intact download, not who made it. For that, check the signed build provenance with the [GitHub CLI](https://cli.github.com), after `gh auth login`:

```bash
gh attestation verify cups-lxc.sh --repo konraddzbik/proxmox-cups-lxc \
  --signer-workflow konraddzbik/proxmox-cups-lxc/.github/workflows/release.yml
```

</details>

<details>
<summary><b>Without questions</b> (scripts, Ansible)</summary>

```bash
bash cups-lxc.sh --yes --hostname printserver --printer 04f9:0054 --ip 192.168.0.6/24 --gw 192.168.0.1
```

Without a terminal the script refuses to run unless you pass `--yes`.

</details>

**You need:** Proxmox VE 8 or 9, internet access for the container, and a bridge (like `vmbr0`) on the same network as your phones, because Bonjour doesn't cross routers.

**Afterwards:**

1. Reserve the container's address on your router (the script prints it).
2. Add the container to your backup job.

> [!TIP]
> **Moving from a Raspberry Pi print server?** Turn the Pi off first, or pass another `--hostname`. Two hosts with the same Bonjour name make Avahi rename one of them (`printserver-2`).

## 🔑 Admin page

AirPrint doesn't need the CUPS admin page, so it's closed. To open it after the installation, run this on the Proxmox host:

```bash
bash -c "$(curl -fsSL https://github.com/konraddzbik/proxmox-cups-lxc/releases/latest/download/cups-lxc.sh)" cups-lxc --existing --ctid <ctid> --remote-admin yes
pct exec <ctid> -- passwd root      # a new container has no root password
```

Then open `https://<container-ip>:631/admin` on the same local network and log in as `root`. The browser warns about the certificate because it's self-signed.

- **Repeat the options you used** at install time, because the others go back to their defaults.
- **To close it again**, run the first command without `--remote-admin yes`.

<details>
<summary><b>Often you don't need it</b>: common tasks from the host</summary>

```bash
pct exec <ctid> -- lpstat -t                  # printer status and waiting jobs
pct exec <ctid> -- cancel -a                  # cancel all jobs
pct exec <ctid> -- cupsenable <queue>         # resume a stopped printer
pct exec <ctid> -- lpoptions -p <queue> -l    # list the printer's settings
```

</details>

## ⚙️ Options

The ones you're most likely to want:

| Flag | Default | |
|---|---|---|
| `--printer VID:PID[:SERIAL]` | the only one found, or a choice | as in `lsusb`, e.g. `04f9:0054`; add the serial if you have two of the same model |
| `--hostname NAME` | `printserver` | shown in AirPrint as `<queue> @ <hostname>` |
| `--queue NAME` | from the model | the printer's name |
| `--ip CIDR` `--gw ADDR` | `dhcp` | static address |
| `--encryption required` | `optional` | refuse print jobs without TLS |
| `--dry-run` | | show the plan, change nothing |

<details>
<summary><b>All options</b></summary>

| Flag | Default | |
|---|---|---|
| `--ctid N` | next free id | container id |
| `--storage NAME` | `local-lvm`, `local-zfs` or the first storage for container disks | root disk |
| `--template-storage NAME` | `local` | where the template is stored |
| `--template FILE` | newest `debian-12-standard`, else 13 | see [Why Debian 12?](#why-debian-12) |
| `--bridge NAME` / `--vlan TAG` | `vmbr0` / none | |
| `--cores` / `--memory` / `--disk` | `1` / `512` MiB / `4` GiB | |
| `--ssh-key FILE` | none | public key(s) for root; without it use `pct enter <id>` |
| `--driver NAME` | `auto` | see [Drivers](#drivers) |
| `--model NAME` | `auto` | `everywhere`, or a PPD from `lpinfo -m` |
| `--paper SIZE` | `A4` | |
| `--network-access local\|any` | `local` | who may print, see [Security](#security) |
| `--remote-admin no\|yes` | `no` | CUPS admin pages from the local network; AirPrint doesn't need them |
| `--auto-updates yes\|no` | `yes` | upgrade packages during setup, then install Debian security updates automatically |
| `--existing --ctid N` | | redo passthrough and CUPS setup in an existing container |
| `--allow-privileged` | | with `--existing`: accept a privileged container, see [Security](#security) |
| `-y`, `--yes` | | no questions |

Value flags can also be set as `CUPS_LXC_*` environment variables: the flag name in capitals, `-` → `_` (`CUPS_LXC_HOSTNAME`, `CUPS_LXC_PRINTER`, …). A flag wins over the variable.

</details>

### Drivers

<details>
<summary><b>Which driver does <code>auto</code> pick?</b></summary>

| Printer | Driver | Debian package |
|---|---|---|
| Speaks **only IPP-over-USB** | `ipp-usb`, driverless | `ipp-usb` |
| Brother (`04f9`) | `brlaser` | `printer-driver-brlaser` |
| HP (`03f0`) | `hpcups` | `printer-driver-hpcups` |
| Samsung (`04e8`) | `splix` | `printer-driver-splix` |
| anything else | `gutenprint` | `printer-driver-gutenprint` |

If a printer offers IPP-over-USB *and* a classic interface, the classic one wins: CUPS opens the printer fresh for every job, so it copes with replugging. Pass `--driver ipp-usb` to force driverless.

The model is matched against `lpinfo -m`. If nothing matches, the script stops and asks you to choose with `--driver`/`--model`; re-run it with `--existing --ctid N`.

`ipp-usb` is **experimental** here. Hotplug events don't reach a container, so a timer checks every 30 s and restarts it if needed. The first job after a power cycle can wait that long.

</details>

### Why Debian 12?

When this was checked against the [Debian security tracker](https://security-tracker.debian.org/tracker/source-package/cups) on 2026-12-30, 20 CUPS vulnerabilities were open in Debian 13 but not in Debian 12, almost all of them fixed there. Debian 12 gets security updates (LTS) until June 2028. This is checked again for every release, and the default changes when 13 catches up. To use 13 anyway, pass `--template` with a name from `pveam available --section system`.

## Security

| | Default | Can be changed with |
|---|---|---|
| **Who can print** | devices on the container's own subnets | `--network-access any` |
| **CUPS admin pages** | nobody on the network | `--remote-admin yes`: local network only, with a password, over TLS |
| **Encryption** | offered (IPPS), not enforced | `--encryption required` |
| **Printed documents** | deleted when the job ends | |
| **Updates** | Debian security updates, automatic | `--auto-updates no` |
| **USB access** | the printer only (others: descriptors, read-only) | `--allow-privileged` |

**Things worth knowing**

- **Printing has no login.** Everyone on the local network can print, as with any AirPrint printer. CUPS believes the user name a client sends, so someone who claims another user's name can see the titles of that user's recent jobs.
- **`--network-access any` can mean the internet.** The container gets a public IPv6 address if your network offers one. Unless your router filters inbound IPv6, anyone can then print.
- **`--remote-admin yes` needs a password.** A new container has none for root, so nobody can log in until you set one, see [Admin page](#-admin-page).
- **Encryption uses a self-signed certificate.** It protects documents from someone listening in, not from someone who impersonates the server. With `--encryption required`, test your devices: Apple doesn't document how every iOS version handles it.
- **Jobs that are waiting are on disk**, unencrypted, until the printer takes them. A backup made at that moment contains them, so encrypt your backups if that matters.
- **USB isolation rests on file permissions.** The container may open USB nodes in general, but only the printer's node belongs to it (matched by serial number, if it has a usable one). A device that another udev rule makes world-writable (`0666`) is open to it too.
- **Privileged containers get every USB device.** Their root is root on the host, so permissions don't hold it back. The script refuses them unless you pass `--allow-privileged`.
- **Two print containers on one host** share the same host uid by default, so root in one could use the other's printer. To separate them, give one its own `lxc.idmap` and set `CUPS_LXC_ROOT_UID`.

Found a problem? See [SECURITY.md](SECURITY.md).

<details>
<summary><b>What exactly changes on the host?</b></summary>

`--dry-run` shows all of it before anything happens:

1. The Debian template is downloaded (`pveam download`) if it isn't there yet. Proxmox checks its checksum against a signed index.
2. The container is created (`pct create … --unprivileged 1 --features nesting=1 --onboot 1`).
3. `/etc/udev/rules.d/70-cups-lxc-<ctid>.rules` gives the printer's device node to the container's root (host uid 100000) and `lp` group (100007), mode `0660`. Devices that an earlier run gave to that uid go back to root first, and udev applies its rules to all USB devices again.
4. Two lines go into the main section of `/etc/pve/lxc/<ctid>.conf`, under Proxmox's own lock:
   ```
   lxc.cgroup2.devices.allow: c 189:* rwm
   lxc.mount.entry: /dev/bus/usb dev/bus/usb none bind,optional,create=dir
   ```

The whole `/dev/bus/usb` is mounted because the printer's node gets a new number at every power cycle.

In a cluster, the config follows a migrated container, but the udev rule and the printer don't.

</details>

## 🔄 Update and uninstall

**Update** an existing setup, also from v0.1.0, by running the new version against it. Repeat the options you used, because the others go back to their defaults:

```bash
bash -c "$(curl -fsSL https://github.com/konraddzbik/proxmox-cups-lxc/releases/latest/download/cups-lxc.sh)" cups-lxc --existing --ctid <ctid>
```

This restarts the container if needed and replaces the CUPS access rules of `/` and `/admin`. It also makes CUPS listen on all of the container's addresses. Rules for other locations stay; `--encryption required` adds TLS to them, and going back to `optional` doesn't remove it there. The original `cupsd.conf` is kept next to it as `.before-cups-lxc`, and the version before the last change as `.before-last-change`.

> [!IMPORTANT]
> v0.1.0 created **Debian 13** containers. An update keeps the Debian version, and with it the [open CUPS vulnerabilities](#why-debian-12). To move to Debian 12, create a new container and destroy the old one.

**Uninstall**, then replug the printer to give it back to the host:

```bash
pct stop <ctid>; pct destroy <ctid>
rm /etc/udev/rules.d/70-cups-lxc-<ctid>.rules && udevadm control --reload
```

If you keep the container, remove the two `lxc.` lines above from its config instead of destroying it.

## 🩺 Troubleshooting

| Symptom | Check |
|---|---|
| Setup failed half-way | The container already exists. Fix the cause and re-run with `--existing --ctid <id>` and the same flags. |
| "CUPS can't see the printer" | In the container, does `lsusb` show it, and does `ls -l /dev/bus/usb/*/*` show its node as `root lp`? If it says `nobody nogroup`, the udev rule didn't apply: replug the printer. |
| Not on the iPhone | Is the phone on the same network or VLAN? Does another host use the same name? Run `avahi-browse -rt _ipp._tcp` in the container. |
| "… matches 2 printers" | Two of the same model: add the serial, `--printer VID:PID:SERIAL`. |
| "container is locked" | A backup or snapshot is running. Wait for it to finish. |
| avahi-daemon doesn't start | `journalctl -u avahi-daemon` in the container. |
| Jobs stuck | `/var/log/cups/error_log` in the container. A printer that went to sleep is usually back after a power cycle. |

## 🧪 Status and development

Early version. The container setup started as [printserver.local](https://github.com/konraddzbik/printserver.local), the same thing for a Raspberry Pi. **Please [open an issue](https://github.com/konraddzbik/proxmox-cups-lxc/issues) with your Proxmox version and printer, whether it works or not.**

```bash
tests/run.sh                                 # stubbed Proxmox and CUPS; needs Linux
shellcheck -x cups-lxc.sh tests/run.sh
```

On a Mac: `docker run --rm -v "$PWD:/repo:ro" debian:13 /repo/tests/run.sh`

CI runs both on pull requests and on `main`.

**Releasing:** check the [CUPS tracker](https://security-tracker.debian.org/tracker/source-package/cups) for whether Debian 12 is still the better default (`pick_template`), set `VERSION`, merge, then push the tag `vX.Y.Z` on `main`. The workflow tests and publishes it.

The script stays a single file on purpose, so you can read it before you run it.

In the spirit of the Proxmox VE community scripts, but an independent project. [MIT](LICENSE) licensed.
