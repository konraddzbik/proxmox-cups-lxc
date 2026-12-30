# Security policy

The script runs as root on a hypervisor, so reports are very welcome.

**Report privately**: [Report a vulnerability](https://github.com/konraddzbik/proxmox-cups-lxc/security/advisories/new) on GitHub. Please don't open a public issue for it.

Please include the script's version (`bash cups-lxc.sh --version`), the Proxmox VE and Debian versions, the flags you used, and how to reproduce it. Fixes go into the latest release only.

## In scope

- Anything that lets someone on the network, a USB device, or root in the container get more than the [security section of the README](README.md#security) says.
- Anything that damages a container config or the host.

## Not in scope

- Bugs in CUPS, Avahi or the drivers themselves: report those to [Debian](https://www.debian.org/security/) or [OpenPrinting](https://github.com/OpenPrinting/cups/security).
- What the options that weaken the defaults are documented to do (`--network-access any`, `--remote-admin yes`, `--allow-privileged`, `--auto-updates no`).
