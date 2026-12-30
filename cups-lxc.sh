#!/usr/bin/env bash
# cups-lxc.sh: create a Debian LXC container on Proxmox VE that runs CUPS + Avahi
# (AirPrint / IPP Everywhere) and pass a USB printer from the host through to it.
#
# Run it on the Proxmox host, as root:
#   bash cups-lxc.sh                  # interactive (whiptail)
#   bash cups-lxc.sh --dry-run        # show what it would do, change nothing
#   bash cups-lxc.sh --yes --printer 04f9:0054 --hostname printserver
#   bash cups-lxc.sh --existing --ctid 110   # re-run setup in an existing container
#
# See README.md for every option, what it changes on the host and how to undo it.
set -euo pipefail
export LC_ALL=C

VERSION="0.2.0"

SYSFS_USB=/sys/bus/usb/devices
UDEV_DIR=/etc/udev/rules.d
USB_DEV_DIR=/dev/bus/usb
LXC_CONF_DIR=/etc/pve/lxc
PVE_LOCK_DIR=/run/lock/lxc        # where Proxmox locks container configs
# Only the tests may point these at a scratch directory.
if [[ ${CUPS_LXC_TEST:-0} == 1 ]]; then
  SYSFS_USB="${CUPS_LXC_TEST_SYSFS:-$SYSFS_USB}"     UDEV_DIR="${CUPS_LXC_TEST_UDEV:-$UDEV_DIR}"
  LXC_CONF_DIR="${CUPS_LXC_TEST_CONF:-$LXC_CONF_DIR}" PVE_LOCK_DIR="${CUPS_LXC_TEST_LOCK:-$PVE_LOCK_DIR}"
  USB_DEV_DIR="${CUPS_LXC_TEST_USBDEV:-$USB_DEV_DIR}"
fi

# ---------------------------------------------------------------- defaults ---
# Precedence: command-line flag > CUPS_LXC_* environment variable > default below.
# (Prefixed so a stray PRINTER, IP or DISK in root's environment can't leak in.)
CTID="${CUPS_LXC_CTID:-}"
CT_HOSTNAME="${CUPS_LXC_HOSTNAME:-printserver}"
STORAGE="${CUPS_LXC_STORAGE:-}"                       # rootfs storage; empty = auto
TEMPLATE_STORAGE="${CUPS_LXC_TEMPLATE_STORAGE:-local}"
TEMPLATE="${CUPS_LXC_TEMPLATE:-}"                     # empty = newest debian-12-standard, else 13
BRIDGE="${CUPS_LXC_BRIDGE:-vmbr0}"
VLAN="${CUPS_LXC_VLAN:-}"
IP="${CUPS_LXC_IP:-dhcp}"                             # dhcp or CIDR, e.g. 192.168.0.6/24
GW="${CUPS_LXC_GW:-}"
CORES="${CUPS_LXC_CORES:-1}"
MEMORY="${CUPS_LXC_MEMORY:-512}"                      # MiB
DISK="${CUPS_LXC_DISK:-4}"                            # GiB
SSH_KEY_FILE="${CUPS_LXC_SSH_KEY:-}"
PRINTER="${CUPS_LXC_PRINTER:-}"                       # vvvv:pppp[:serial]; empty = detect
QUEUE="${CUPS_LXC_QUEUE:-}"                           # empty = derived from the printer
DRIVER="${CUPS_LXC_DRIVER:-auto}"                     # auto|brlaser|hpcups|splix|gutenprint|ipp-usb|none
MODEL="${CUPS_LXC_MODEL:-auto}"                       # auto|everywhere|<PPD name from lpinfo -m>
PAPER="${CUPS_LXC_PAPER:-A4}"
NETWORK_ACCESS="${CUPS_LXC_NETWORK_ACCESS:-local}"    # local|any
REMOTE_ADMIN="${CUPS_LXC_REMOTE_ADMIN:-no}"           # no|yes (local network only)
ENCRYPTION="${CUPS_LXC_ENCRYPTION:-optional}"         # optional|required
AUTO_UPDATES="${CUPS_LXC_AUTO_UPDATES:-yes}"          # yes|no
ROOT_UID="${CUPS_LXC_ROOT_UID:-100000}"               # host uid of the container's root (default idmap)
ASSUME_YES=0 DRY_RUN=0 EXISTING=0 ALLOW_PRIVILEGED=0 PRIVILEGED=0 NEEDS_RESTART=0

# ----------------------------------------------------------------- helpers ---
if [[ -t 1 ]]; then C_B=$'\033[1;36m' C_G=$'\033[1;32m' C_Y=$'\033[1;33m' C_R=$'\033[1;31m' C_0=$'\033[0m'
else C_B="" C_G="" C_Y="" C_R="" C_0=""; fi
log()  { printf '%s==>%s %s\n' "$C_B" "$C_0" "$*"; }
ok()   { printf '%s  ✓%s %s\n' "$C_G" "$C_0" "$*"; }
warn() { printf '%s  !%s %s\n' "$C_Y" "$C_0" "$*" >&2; }
die()  { printf '%s  ✗%s %s\n' "$C_R" "$C_0" "$*" >&2; exit 1; }

# Every change to the host goes through run() or write_file(), so --dry-run prints
# exactly what a real run would do there. What happens inside the new container is
# summarised by ct_plan().
run() {
  if (( DRY_RUN )); then
    local a out="    [dry-run]"
    for a in "$@"; do
      if [[ $a =~ ^[A-Za-z0-9_./:=,@+*-]+$ ]]; then out+=" $a"; else out+=" '${a//\'/\'\\\'\'}'"; fi
    done
    printf '%s\n' "$out"
  else
    "$@"
  fi
}
write_file() {  # write_file <path> <content>
  local path="$1" content="$2"
  if (( DRY_RUN )); then
    printf '    [dry-run] write %s:\n' "$path"
    printf '%s\n' "$content" | sed 's/^/        /'
  else
    printf '%s\n' "$content" >"$path"
  fi
}

# Run a command in the container. pct exec hands the caller's environment to the
# container by default, so start it from an empty one: root's shell may hold secrets.
# No terminal on stdin either, or its output could go there directly, past printable().
pct_exec() {
  env -i PATH="$PATH" TERM="${TERM:-dumb}" LC_ALL=C pct exec "$CTID" -- "$@" </dev/null
}
# The container's output is not trusted to be plain text (it may be an old container):
# drop control characters, also the UTF-8 form of the C1 ones (0xC2 0x80-0x9F), so it
# can't send escape sequences to root's terminal.
printable() { LC_ALL=C sed -u -e 's/[\x00-\x08\x0b-\x1f\x7f]//g' -e 's/\xc2[\x80-\x9f]/?/g'; }
# From the moment the container exists, every failure has to say how to continue: a plain
# re-run would create a second container. An EXIT trap, so no failure can miss it.
hint_on_failure() {
  (( ! DRY_RUN )) || return 0
  trap 'rc=$?; (( rc == 0 )) || warn "To continue, fix the cause and re-run with --existing --ctid $CTID and all the options you used, not as a new container."' EXIT
}

usage() {
  cat <<EOF
cups-lxc.sh $VERSION: CUPS + AirPrint in a Proxmox LXC container, with USB printer passthrough.

Usage: bash cups-lxc.sh [options]

Container
  --ctid N              container id (default: next free id)
  --hostname NAME       hostname, also the Bonjour name (default: printserver)
  --storage NAME        storage for the root disk (default: local-lvm/local-zfs/first rootdir storage)
  --template-storage N  storage that holds templates (default: local)
  --template FILE       template file name (default: newest debian-12-standard, else 13)
  --bridge NAME         network bridge (default: vmbr0)
  --vlan TAG            VLAN tag
  --ip dhcp|CIDR        address (default: dhcp; reserve it on the router)
  --gw ADDR             gateway, needed with a static --ip
  --cores N  --memory MiB  --disk GiB   (default: 1, 512, 4)
  --ssh-key FILE        public key(s) for root in the container (default: none; use 'pct enter')

Printer
  --printer VID:PID[:SERIAL]
                        USB printer to pass through (default: the only one found, or ask)
  --queue NAME          CUPS queue name (default: from the printer model)
  --driver NAME         auto|brlaser|hpcups|splix|gutenprint|ipp-usb|none (default: auto)
  --model NAME          auto|everywhere|<PPD from 'lpinfo -m'> (default: auto)
  --paper SIZE          default media (default: A4)
  --network-access V    who may print: local (LAN only, default) | any
  --remote-admin V      CUPS admin pages from the local network: no (default) | yes
  --encryption V        optional (default) | required: refuse print jobs without TLS
  --auto-updates V      install Debian security updates automatically: yes (default) | no

Run
  --existing            re-run passthrough + setup on the existing container --ctid
  --allow-privileged    with --existing: accept a privileged container. Its root can
                        then use EVERY USB device of the host, not only the printer
  --dry-run             print what would change, change nothing
  -y, --yes             no questions; required when there is no terminal
  -h, --help            this help
  --version             print the version
EOF
}

parse_args() {
  local need
  while (( $# )); do
    case "$1" in
      --ctid|--hostname|--storage|--template-storage|--template|--bridge|--vlan|--ip|--gw|\
      --cores|--memory|--disk|--ssh-key|--printer|--queue|--driver|--model|--paper|\
      --network-access|--remote-admin|--encryption|--auto-updates)
        need="$1"; (( $# >= 2 )) || die "$need needs a value"
        # No value starts with '-', so this is a forgotten one that would swallow a flag.
        [[ $2 != -* ]] || die "$need needs a value, got '$2'"
        case "$need" in
          --ctid) CTID="$2" ;;               --hostname) CT_HOSTNAME="$2" ;;
          --storage) STORAGE="$2" ;;         --template-storage) TEMPLATE_STORAGE="$2" ;;
          --template) TEMPLATE="$2" ;;       --bridge) BRIDGE="$2" ;;
          --vlan) VLAN="$2" ;;               --ip) IP="$2" ;;
          --gw) GW="$2" ;;                   --cores) CORES="$2" ;;
          --memory) MEMORY="$2" ;;           --disk) DISK="$2" ;;
          --ssh-key) SSH_KEY_FILE="$2" ;;    --printer) PRINTER="$2" ;;
          --queue) QUEUE="$2" ;;             --driver) DRIVER="$2" ;;
          --model) MODEL="$2" ;;             --paper) PAPER="$2" ;;
          --network-access) NETWORK_ACCESS="$2" ;;
          --remote-admin) REMOTE_ADMIN="$2" ;;
          --encryption) ENCRYPTION="$2" ;;   --auto-updates) AUTO_UPDATES="$2" ;;
          *) die "internal error: $need is not handled" ;;
        esac
        shift 2 ;;
      --existing) EXISTING=1; shift ;;
      --allow-privileged) ALLOW_PRIVILEGED=1; shift ;;
      --dry-run)  DRY_RUN=1; shift ;;
      -y|--yes)   ASSUME_YES=1; shift ;;
      -h|--help)  usage; exit 0 ;;
      --version)  echo "$VERSION"; exit 0 ;;
      *) usage >&2; die "unknown argument: $1" ;;
    esac
  done
}

# Everything that ends up in a command line, a config file or a udev rule is
# validated against a strict pattern first.
validate() {
  local octet='(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])'
  local ipv4="$octet(\\.$octet){3}"
  [[ -z $CTID || $CTID =~ ^[1-9][0-9]{2,8}$ ]]       || die "--ctid '$CTID': a number from 100"
  # An existing container keeps its hostname, whatever it is.
  (( EXISTING )) || [[ $CT_HOSTNAME =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "--hostname '$CT_HOSTNAME': lowercase letters, digits, '-'"
  [[ -z $STORAGE || $STORAGE =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die "--storage '$STORAGE' is not a storage id"
  [[ $TEMPLATE_STORAGE =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die "--template-storage '$TEMPLATE_STORAGE' is not a storage id"
  [[ -z $TEMPLATE || $TEMPLATE =~ ^[A-Za-z0-9][A-Za-z0-9_.+-]*\.tar\.(gz|xz|zst)$ ]] || die "--template '$TEMPLATE' is not a template file name"
  [[ $BRIDGE =~ ^[A-Za-z0-9_.-]{1,15}$ ]]            || die "--bridge '$BRIDGE' is not an interface name"
  [[ -z $VLAN || ($VLAN =~ ^[0-9]{1,4}$ && $VLAN -ge 1 && $VLAN -le 4094) ]] || die "--vlan '$VLAN': 1-4094"
  [[ $IP == dhcp || $IP =~ ^$ipv4/([1-9]|[12][0-9]|3[0-2])$ ]] || die "--ip '$IP': 'dhcp' or an IPv4 CIDR like 192.168.0.6/24"
  [[ -z $GW || $GW =~ ^$ipv4$ ]] || die "--gw '$GW' is not an IPv4 address"
  [[ $IP == dhcp || -n $GW ]]                         || die "a static --ip needs --gw"
  [[ $CORES =~ ^[1-9][0-9]?$ ]]                       || die "--cores '$CORES': 1-99"
  [[ $MEMORY =~ ^[0-9]+$ && $MEMORY -ge 128 ]]        || die "--memory '$MEMORY': MiB, at least 128"
  [[ $DISK =~ ^[0-9]+$ && $DISK -ge 2 ]]              || die "--disk '$DISK': GiB, at least 2"
  [[ -z $SSH_KEY_FILE || -r $SSH_KEY_FILE ]]          || die "--ssh-key '$SSH_KEY_FILE' is not readable"
  if [[ -n $SSH_KEY_FILE ]] && grep -q 'PRIVATE KEY' "$SSH_KEY_FILE"; then die "--ssh-key '$SSH_KEY_FILE' is a private key: pass the .pub file"; fi
  [[ -z $PRINTER || $PRINTER =~ ^[0-9a-f]{4}:[0-9a-f]{4}(:[A-Za-z0-9\ ._-]+)?$ ]] || die "--printer '$PRINTER': VID:PID or VID:PID:SERIAL, the ids in lowercase hex, e.g. 04f9:0054 (see lsusb)"
  [[ -z $QUEUE || $QUEUE =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,126}$ ]] || die "--queue '$QUEUE': letters, digits, '_', '.', '-', starting with a letter or digit"
  [[ $DRIVER =~ ^(auto|brlaser|hpcups|splix|gutenprint|ipp-usb|none)$ ]] || die "--driver '$DRIVER' is not one of auto|brlaser|hpcups|splix|gutenprint|ipp-usb|none"
  [[ $MODEL =~ ^(auto|everywhere|[A-Za-z0-9_.:/+-]+)$ ]] || die "--model '$MODEL' is not a valid model"
  [[ $PAPER =~ ^[A-Za-z0-9_.-]+$ ]]                   || die "--paper '$PAPER' is not a media name"
  [[ $NETWORK_ACCESS =~ ^(local|any)$ ]]              || die "--network-access must be 'local' or 'any'"
  [[ $REMOTE_ADMIN =~ ^(yes|no)$ ]]                   || die "--remote-admin must be 'yes' or 'no'"
  [[ $ENCRYPTION =~ ^(optional|required)$ ]]          || die "--encryption must be 'optional' or 'required'"
  [[ $AUTO_UPDATES =~ ^(yes|no)$ ]]                   || die "--auto-updates must be 'yes' or 'no'"
  [[ $ROOT_UID =~ ^(0|[1-9][0-9]{0,8})$ ]]            || die "CUPS_LXC_ROOT_UID '$ROOT_UID' is not a uid"
  (( ! EXISTING )) || [[ -n $CTID ]]                  || die "--existing needs --ctid"
}

preflight() {
  local t
  (( BASH_VERSINFO[0] >= 4 )) || die "bash 4+ needed"
  for t in pct pveam pvesh pvesm udevadm flock; do
    command -v "$t" >/dev/null || die "'$t' not found: run this on a Proxmox VE host"
  done
  (( DRY_RUN )) || [[ $EUID -eq 0 || ${CUPS_LXC_TEST:-0} == 1 ]] || die "run as root on the Proxmox host"
}

# ------------------------------------------------------- printer detection ---
# A USB printer is a device with an interface of class 07. Protocol 04 on that
# interface means IPP-over-USB (driverless; handled by ipp-usb).
clean() { tr -c 'A-Za-z0-9 ._-' ' ' <<<"$1" | sed -E 's/ +/ /g; s/^ //; s/ $//'; }
rd()    { [[ -r $1 ]] && clean "$(<"$1")" || true; }

# ipp field: 0 = classic interface only, 1 = both, 2 = IPP-over-USB only.
list_printers() {  # vid:pid|ipp|manufacturer|product|serial, one per printer
  local d intf classic ipp
  for d in "$SYSFS_USB"/*; do
    [[ -r $d/idVendor && -r $d/idProduct ]] || continue
    classic=0 ipp=0
    for intf in "$d"/*:*; do
      [[ -r $intf/bInterfaceClass ]] || continue
      [[ $(<"$intf/bInterfaceClass") == 07 ]] || continue
      if [[ $(<"$intf/bInterfaceProtocol") == 04 ]]; then ipp=1; else classic=1; fi
    done
    (( classic || ipp )) || continue
    if (( ipp && ! classic )); then ipp=2; fi
    printf '%s:%s|%s|%s|%s|%s\n' "$(<"$d/idVendor")" "$(<"$d/idProduct")" "$ipp" \
      "$(rd "$d/manufacturer")" "$(rd "$d/product")" "$(rd "$d/serial")"
  done
}

# Is this the serial exactly as the kernel reports it, and not one clean() has changed?
usb_serial_is() {  # usb_serial_is <vid:pid> <serial>
  local d
  for d in "$SYSFS_USB"/*; do
    [[ -r $d/serial && -r $d/idVendor && -r $d/idProduct ]] || continue
    if [[ "$(<"$d/idVendor"):$(<"$d/idProduct")" == "$1" && "$(tr -d '\0' <"$d/serial")" == "$2" ]]; then return 0; fi
  done
  return 1
}

P_ID="" P_IPP=0 P_MAKE="" P_PRODUCT="" P_SERIAL=""
# The printers in found[] as --printer values: vid:pid, plus the serial if there is one.
printer_ids() {
  local line id ser
  for line in "$@"; do IFS='|' read -r id _ _ _ ser <<<"$line"; printf '%s\n' "$id${ser:+:$ser}"; done
}
select_printer() {
  local -a found=() items=() match=() ids=()
  local i choice="" id mk pr
  mapfile -t found < <(list_printers)
  (( ${#found[@]} )) || die "no USB printer found on this host. Plug it in, power it on, and check 'lsusb'."
  mapfile -t ids < <(printer_ids "${found[@]}")

  if [[ -n $PRINTER ]]; then choice="$PRINTER"
  elif (( ${#found[@]} == 1 )); then choice="${ids[0]}"
  elif interactive; then
    for i in "${!found[@]}"; do
      IFS='|' read -r id _ mk pr _ <<<"${found[i]}"
      items+=("${ids[i]}" "$mk $pr" OFF)
    done
    items[2]=ON
    choice="$(whiptail --title "cups-lxc" --radiolist "Several USB printers found. Which one goes to the container?" \
      16 76 6 "${items[@]}" 3>&1 1>&2 2>&3)" || die "cancelled"
  else
    die "several USB printers found; pick one with --printer: $(printf '%s ' "${ids[@]}")"
  fi
  for i in "${!found[@]}"; do
    if [[ $choice == "${ids[i]}" || $choice == "${found[i]%%|*}" ]]; then match+=("${found[i]}"); fi
  done
  (( ${#match[@]} )) || die "printer $choice not found. USB printers on this host: $(printf '%s ' "${ids[@]}")"
  (( ${#match[@]} == 1 )) || die "$choice matches ${#match[@]} printers. Pick one with --printer VID:PID:SERIAL, or unplug the others: $(printf '%s ' "${ids[@]}")"
  IFS='|' read -r P_ID P_IPP P_MAKE P_PRODUCT P_SERIAL <<<"${match[0]}"
  PRINTER="$P_ID"
  ok "printer $P_ID: ${P_MAKE:-?} ${P_PRODUCT:-?}${P_SERIAL:+ (serial $P_SERIAL)}"
}

# A classic interface is preferred even when IPP-over-USB is offered too: CUPS's usb
# backend starts fresh for every job, so it copes with the printer being replugged.
# ipp-usb is a long-running daemon that relies on hotplug events, which don't reach
# a container, so it's only the default for printers that speak nothing else.
pick_driver() {  # pick_driver <vid> <ipp: 0|1|2>
  if [[ $2 == 2 ]]; then echo ipp-usb; return; fi
  case "$1" in
    04f9) echo brlaser ;;      # Brother (monochrome lasers; others fall back to the PPD list)
    03f0) echo hpcups ;;       # HP
    04e8) echo splix ;;        # Samsung
    *)    echo gutenprint ;;   # broad fallback: Canon, Epson, Lexmark, ...
  esac
}

# ---------------------------------------------------------------- defaults ---
interactive() { (( ! ASSUME_YES )) && [[ -t 0 && -t 1 ]] && command -v whiptail >/dev/null; }

pick_storage() {
  local -a ids
  mapfile -t ids < <(pvesm status -content rootdir 2>/dev/null | awk 'NR>1 && $3=="active" {print $1}')
  (( ${#ids[@]} )) || die "no active storage for container disks (pvesm status -content rootdir)"
  local s
  for s in local-lvm local-zfs; do [[ " ${ids[*]} " == *" $s "* ]] && { echo "$s"; return; }; done
  echo "${ids[0]}"
}

# Debian 12 first, because it got CUPS security fixes that 13 didn't. README, "Why Debian
# 12?", has the details; the release steps there include checking whether that still holds.
pick_template() {
  local t="" v
  for v in 12 13; do
    t="$(pveam available --section system 2>/dev/null | awk '{print $2}' \
          | grep -E "^debian-$v-standard_.*_amd64\\.tar\\.(zst|xz|gz)\$" | sort -V | tail -n1)" || true
    [[ -z $t ]] || break
  done
  [[ -n $t ]] || die "no Debian 12/13 template in 'pveam available' (run 'pveam update', or pass --template)"
  echo "$t"
}

# Runs before and again after the Advanced dialog, which can change any of these.
fill_defaults() {
  local h
  if (( EXISTING )); then
    [[ -f $LXC_CONF_DIR/$CTID.conf ]] || die "container $CTID not found ($LXC_CONF_DIR/$CTID.conf)"
    h="$(conf_get "$LXC_CONF_DIR/$CTID.conf" lock)"   # checked again under Proxmox's lock
    [[ -z $h ]] || die "container $CTID is locked ($(printable <<<"$h")): wait for the running task, or 'pct unlock $CTID' if it's stale"
    h="$(conf_get "$LXC_CONF_DIR/$CTID.conf" hostname)"
    h="$(printable <<<"$h")"; [[ -z $h ]] || CT_HOSTNAME="$h"
    # Proxmox writes "unprivileged: 1" for unprivileged containers and omits the key
    # for privileged ones. Root in those is root on the host: no file permission
    # keeps it from the other USB devices.
    if [[ "$(conf_get "$LXC_CONF_DIR/$CTID.conf" unprivileged)" != 1 ]]; then
      (( ALLOW_PRIVILEGED )) || die "container $CTID is privileged: its root could use every USB device of this host, not only the printer. Create a new container instead (without --existing), or accept that with --allow-privileged."
      PRIVILEGED=1 ROOT_UID=0
    fi
  else
    if [[ -n $CTID ]]; then
      pvesh get /cluster/nextid --vmid "$CTID" >/dev/null 2>&1 || die "id $CTID is already in use"
    else
      CTID="$(pvesh get /cluster/nextid)"
    fi
    [[ -n $STORAGE ]] || STORAGE="$(pick_storage)"
    [[ -n $TEMPLATE ]] || TEMPLATE="$(pick_template)"
  fi
  [[ $DRIVER != auto ]] || DRIVER="$(pick_driver "${P_ID%%:*}" "$P_IPP")"
  if [[ -z $QUEUE ]]; then
    local base="${P_PRODUCT:-Printer}"; base="${base% series}"
    QUEUE="$(tr ' ' '_' <<<"$base" | tr -cd 'A-Za-z0-9_.-' | sed 's/^[^A-Za-z0-9]*//')"
    QUEUE="${QUEUE:0:64}"; [[ -n $QUEUE ]] || QUEUE=Printer
  fi
}

advanced_dialog() {
  local v
  ask() {  # ask <var> <prompt>
    v="$(whiptail --title "cups-lxc: advanced" --inputbox "$2" 9 70 "${!1}" 3>&1 1>&2 2>&3)" || die "cancelled"
    printf -v "$1" '%s' "$v"
  }
  (( EXISTING )) || {
    ask CTID "Container id"; ask CT_HOSTNAME "Hostname (also the Bonjour name)"
    ask STORAGE "Storage for the root disk"; ask BRIDGE "Bridge"; ask VLAN "VLAN tag (empty = none)"
    ask IP "IPv4: dhcp or CIDR (e.g. 192.168.0.6/24)"; ask GW "Gateway (static IP only)"
    ask CORES "CPU cores"; ask MEMORY "Memory (MiB)"; ask DISK "Disk (GiB)"
    ask SSH_KEY_FILE "SSH public key file for root (empty = none)"
  }
  ask QUEUE "CUPS queue name"
  ask DRIVER "Driver: auto|brlaser|hpcups|splix|gutenprint|ipp-usb|none"
  ask MODEL "Model: auto|everywhere|<PPD name>"
  ask PAPER "Paper size"
}

plan() {
  cat <<EOF

  Proxmox: $( ((EXISTING)) && echo "existing container $CTID" || echo "new container $CTID from $TEMPLATE_STORAGE:vztmpl/$TEMPLATE")
EOF
  (( EXISTING )) || cat <<EOF
  CT:      hostname $CT_HOSTNAME, $CORES core(s), $MEMORY MiB, ${DISK} GiB on $STORAGE, unprivileged, starts on boot
  Network: $BRIDGE${VLAN:+ (VLAN $VLAN)}, IPv4 $IP${GW:+ via $GW}, IPv6 auto
EOF
  cat <<EOF
  Printer: $PRINTER ${P_MAKE} ${P_PRODUCT} → queue "$QUEUE", driver $DRIVER, model $MODEL, paper $PAPER
  CUPS:    network access $NETWORK_ACCESS, remote admin $REMOTE_ADMIN, encryption $ENCRYPTION
  Updates: $([[ $AUTO_UPDATES == yes ]] && echo "upgrade packages now, then Debian security updates automatically" || echo "none: you update the container yourself")
  Host:    udev rule $UDEV_DIR/70-cups-lxc-$CTID.rules (printer owned by the container's root),
           /dev/bus/usb bind-mounted into the container
EOF
  (( ! EXISTING )) || cat <<EOF
           the container is restarted if that isn't active yet
  Note:    replaces the CUPS access rules of / and /admin (earlier versions of cupsd.conf are kept)
EOF
  # Part of the plan, so they are on screen before the confirmation.
  (( ! PRIVILEGED )) || printf '\n  WARNING: privileged container: its root can use EVERY USB device of this host.\n'
  [[ $NETWORK_ACCESS != any ]] || printf '\n  WARNING: anyone who can reach the container can print. It may get a public IPv6\n           address: make sure your router filters inbound IPv6.\n'
  echo
}

# ------------------------------------------------------------- host steps ---
# A container config is "key: value" lines, then optional [snapshot] and
# [pve:pending] sections. Only the part before the first "[" is the running config.
conf_main() { if [[ -f $1 ]]; then awk '/^\[/{exit} {print}' "$1"; fi; }
conf_get()  { conf_main "$1" | awk -v k="$2:" '$1==k {sub(/^[^:]*: */, ""); print; exit}'; }
# Add the missing lines at the end of the main section. Sets CONF_CHANGED.
# Proxmox's own lock is held for the check and the edit, and the new file replaces the
# old one by rename (what Proxmox does too), so a crash or a backup job at the wrong
# moment can't leave a truncated config or lose an edit.
CONF_CHANGED=0
conf_ensure() {  # conf_ensure <file> <line>...
  local file="$1" l tmp fd; shift
  local -a missing=()
  CONF_CHANGED=0
  if (( ! DRY_RUN )); then
    mkdir -p "$PVE_LOCK_DIR"
    exec {fd}>>"$PVE_LOCK_DIR/pve-config-$CTID.lock"
    flock -w 10 "$fd" || die "the config of container $CTID is locked by another Proxmox task; try again when it's done"
    [[ -f $file ]] || die "$file not found"
    l="$(conf_get "$file" lock)"
    [[ -z $l ]] || die "container $CTID is locked ($l): wait for the running task, or 'pct unlock $CTID' if it's stale"
  fi
  for l in "$@"; do
    if conf_main "$file" | grep -qxF "$l"; then ok "already in $file: ${l%%:*}"; else missing+=("$l"); fi
  done
  if (( ${#missing[@]} && DRY_RUN )); then
    printf '    [dry-run] add to %s (main section):\n' "$file"
    printf '        %s\n' "${missing[@]}"
    CONF_CHANGED=1   # so the dry run shows the restart too
  elif (( ${#missing[@]} )); then
    tmp="$file.tmp.$$"
    if ! { conf_main "$file" && printf '%s\n' "${missing[@]}" && awk '/^\[/{f=1} f' "$file"; } >"$tmp" || ! mv -f "$tmp" "$file"; then
      rm -f "$tmp"; die "couldn't write $file (is the cluster quorate?); it is unchanged"
    fi
    CONF_CHANGED=1
  fi
  # Release before pct start/reboot, which take the same lock.
  if (( ! DRY_RUN )); then exec {fd}>&-; fi
}

create_ct() {
  log "Template"
  if pveam list "$TEMPLATE_STORAGE" 2>/dev/null | grep -qF "vztmpl/$TEMPLATE"; then
    ok "$TEMPLATE already downloaded"
  else
    run pveam update
    run pveam download "$TEMPLATE_STORAGE" "$TEMPLATE"
  fi

  log "Container $CTID"
  local net="name=eth0,bridge=$BRIDGE,ip=$IP${GW:+,gw=$GW},ip6=auto${VLAN:+,tag=$VLAN}"
  local -a args=(
    "$CTID" "$TEMPLATE_STORAGE:vztmpl/$TEMPLATE"
    --hostname "$CT_HOSTNAME" --cores "$CORES" --memory "$MEMORY" --swap 512
    --rootfs "$STORAGE:$DISK" --net0 "$net" --ostype debian
    --unprivileged 1 --features nesting=1 --onboot 1 --tags "cups;airprint"
    --description "CUPS + AirPrint, USB printer $PRINTER. Created by cups-lxc.sh $VERSION."
  )
  [[ -z $SSH_KEY_FILE ]] || args+=(--ssh-public-keys "$SSH_KEY_FILE")
  run pct create "${args[@]}"
}

passthrough() {
  log "USB passthrough"
  local conf="$LXC_CONF_DIR/$CTID.conf" rule="$UDEV_DIR/70-cups-lxc-$CTID.rules"
  local vid="${P_ID%%:*}" pid="${P_ID##*:}" match other id
  if conf_main "$conf" | grep -q '^lxc\.idmap'; then
    warn "$conf has a custom lxc.idmap; the udev rule assumes the container's root is host uid $ROOT_UID (set CUPS_LXC_ROOT_UID if not)"
  fi

  # Match the serial too, so an identical printer isn't handed over as well. Only a
  # serial that needs no quoting goes into the rule.
  match="ATTR{idVendor}==\"$vid\", ATTR{idProduct}==\"$pid\""
  if [[ $P_SERIAL =~ ^[A-Za-z0-9._-]+$ ]] && usb_serial_is "$P_ID" "$P_SERIAL"; then
    match+=", ATTR{serial}==\"$P_SERIAL\""
  else
    warn "the printer has no usable serial number: every USB device with id $P_ID goes to the container"
  fi

  # Containers with the same id mapping share the host uid of their root, so they
  # can open each other's printers.
  for other in "$UDEV_DIR"/70-cups-lxc-*.rules; do
    [[ -f $other && $other != "$rule" ]] || continue
    id="${other##*70-cups-lxc-}"; id="${id%.rules}"
    if [[ ! -f $LXC_CONF_DIR/$id.conf ]]; then warn "$other is left over from a container that isn't on this host: remove it if you don't need it"
    elif grep -q "OWNER=\"$ROOT_UID\"" "$other"; then warn "containers $CTID and $id have the same id mapping, so root in one can use the other's printer (README: Security)"; fi
  done

  # The printer's device node belongs to the container's root (and its 'lp' group,
  # gid 7 inside), so CUPS in the container can open it.
  local lp_gid=$(( ROOT_UID == 0 ? 7 : ROOT_UID + 7 ))
  write_file "$rule" "# Managed by cups-lxc.sh: USB printer $P_ID for container $CTID
SUBSYSTEM==\"usb\", ENV{DEVTYPE}==\"usb_device\", $match, OWNER=\"$ROOT_UID\", GROUP=\"$lp_gid\", MODE=\"0660\""
  run udevadm control --reload
  # udev sets an owner only where a rule names one, so a device that an earlier rule
  # handed over would stay with the container. Take all back, then apply the rules to
  # every USB device (other print containers get theirs again).
  if (( ROOT_UID != 0 )) && [[ -d $USB_DEV_DIR ]]; then
    run find "$USB_DEV_DIR" -type c -uid "$ROOT_UID" -exec chown root:root '{}' +
  fi
  run udevadm trigger --subsystem-match=usb
  run udevadm settle --timeout=10

  # Bind the whole /dev/bus/usb, not one device node: the node's number changes
  # every time the printer is unplugged or power-cycled. The udev rule above decides
  # which node an unprivileged container may actually open.
  conf_ensure "$conf" "lxc.cgroup2.devices.allow: c 189:* rwm" \
                      "lxc.mount.entry: /dev/bus/usb dev/bus/usb none bind,optional,create=dir"
  NEEDS_RESTART=$CONF_CHANGED
}

start_ct() {
  log "Start"
  if (( EXISTING )); then
    if [[ "$(pct status "$CTID" 2>/dev/null)" == *running* ]]; then
      # Also when an earlier run added the config lines but didn't get to the restart.
      (( NEEDS_RESTART )) || pct_exec test -d /dev/bus/usb || NEEDS_RESTART=1
      (( ! NEEDS_RESTART )) || run pct reboot "$CTID" || die "container $CTID didn't restart."
    else
      run pct start "$CTID" || die "container $CTID didn't start."
    fi
  else
    run pct start "$CTID" || die "container $CTID didn't start."
  fi
  (( ! DRY_RUN )) || return 0
  local _
  for _ in $(seq 30); do
    pct_exec getent ahostsv4 deb.debian.org >/dev/null 2>&1 && { ok "network up"; return 0; }
    sleep 2
  done
  die "container $CTID has no network/DNS after 60 s (check bridge, DHCP, gateway)."
}

# ------------------------------------------------- inside the container ---
# These functions are shipped into the container with `declare -f` and run there
# by `pct exec`. Their only inputs are the P_* variables, validated above.
CT_FUNCS=(ct_package_list ct_cupsctl_flags ct_install ct_configure_cups ct_add_queue ct_provision ct_verify)

# Used on both sides, so the dry run can't differ from what is done.
# Recommends aren't installed: cups-daemon's pull in cups-browsed, ipp-usb and colord.
ct_package_list() {  # ct_package_list <driver> <auto-updates: yes|no>
  printf '%s\n' cups cups-client cups-filters avahi-daemon avahi-utils ca-certificates curl usbutils
  case "$1" in
    brlaser|hpcups|splix|gutenprint) echo "printer-driver-$1" ;;
    ipp-usb)                         echo ipp-usb ;;
  esac
  [[ $2 != yes ]] || echo unattended-upgrades
}
ct_cupsctl_flags() {  # ct_cupsctl_flags <network-access> <remote-admin>
  printf '%s\n' --share-printers WebInterface=Yes PreserveJobHistory=3600 PreserveJobFiles=No
  if [[ $1 == any ]]; then echo --remote-any; else echo --no-remote-any; fi
  if [[ $2 == yes ]]; then echo --remote-admin; else echo --no-remote-admin; fi
}

# shellcheck disable=SC2153  # P_* come from the environment set by ct_run
ct_provision() {
  set -euo pipefail
  export LC_ALL=C DEBIAN_FRONTEND=noninteractive
  say() { printf '    [ct] %s\n' "$*"; }
  fail() { printf '    [ct] ERROR: %s\n' "$*" >&2; exit 1; }
  ct_install
  ct_configure_cups
  ct_add_queue
}

# shellcheck disable=SC2153
ct_install() {
  local etc="${P_ETC:-/etc}" try
  local updates="$etc/apt/apt.conf.d/52cups-lxc-updates"
  local -a pkgs=()
  # An automatic update may be running, so wait for its lock.
  local -a apt=(apt-get -y -qq -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold
                  -o DPkg::Lock::Timeout=300)
  mapfile -t pkgs < <(ct_package_list "$P_DRIVER" "$P_AUTO_UPDATES")

  # cups-browsed would add its own queues for IPP printers it finds, and has a history
  # of remote holes. Mask it first, so it never starts, whatever pulls it in.
  systemctl mask --now cups-browsed.service >/dev/null 2>&1 || true

  # That timeout doesn't cover the lock on the package lists.
  for try in $(seq 12); do
    if apt-get update -qq; then break; fi
    (( try < 12 )) || fail "apt-get update keeps failing (see above)"
    sleep "${P_WAIT:-10}"
  done
  if [[ $P_AUTO_UPDATES == yes ]]; then
    say "upgrading installed packages"
    "${apt[@]}" upgrade >/dev/null
  fi
  say "installing ${pkgs[*]}"
  "${apt[@]}" install --no-install-recommends "${pkgs[@]}" >/dev/null

  # Our own file, read after the 20auto-upgrades of the package or the admin. Switching
  # off only applies if we switched it on: the admin's own setup is left alone.
  if [[ $P_AUTO_UPDATES == yes ]]; then
    printf 'APT::Periodic::%s "1";\n' Update-Package-Lists Unattended-Upgrade >"$updates"
    systemctl enable --now apt-daily.timer apt-daily-upgrade.timer >/dev/null \
      || fail "couldn't turn on the apt timers for automatic updates (masked?). Unmask them, or use --auto-updates no."
  elif [[ -f $updates ]]; then
    printf 'APT::Periodic::Unattended-Upgrade "0";\n' >"$updates"
    say "automatic updates turned off in $updates (delete it to use your own setting)"
  fi
  if grep -q '^VERSION_ID="13"' "$etc/os-release"; then
    say "NOTE: this container runs Debian 13, whose CUPS may lack security fixes that Debian 12 has:"
    say "      https://github.com/konraddzbik/proxmox-cups-lxc#why-debian-12. To move to 12, create a new container."
  fi

  # avahi-daemon's nproc limit counts processes of the shared uid range in an
  # unprivileged container and can stop it from starting.
  # Wide-area DNS isn't needed for Bonjour; off, as Debian advises for CVE-2024-52615/6.
  local avahi_conf="$etc/avahi/avahi-daemon.conf"
  [[ ! -f $avahi_conf ]] || sed -i -e 's/^rlimit-nproc=/#rlimit-nproc=/' \
    -e 's/^#\{0,1\}enable-wide-area=.*/enable-wide-area=no/' "$avahi_conf"

  if [[ $P_DRIVER == ipp-usb ]]; then
    # ipp-usb is normally started by udev, which doesn't run in a container.
    cat >/etc/systemd/system/ipp-usb-standalone.service <<'UNIT'
[Unit]
Description=ipp-usb (standalone, for LXC)
After=network.target avahi-daemon.service
[Service]
ExecStart=/usr/sbin/ipp-usb standalone
Restart=on-failure
[Install]
WantedBy=multi-user.target
UNIT
    # Hotplug events don't reach a container, so ipp-usb doesn't notice the printer
    # coming back after a power cycle. A watchdog restarts it when its port is gone.
    cat >/etc/systemd/system/ipp-usb-watchdog.service <<'UNIT'
[Unit]
Description=Restart ipp-usb when the printer has come back
[Service]
Type=oneshot
ExecStart=/bin/bash -c 'exec 3<>/dev/tcp/127.0.0.1/60000 || systemctl restart ipp-usb-standalone.service'
UNIT
    cat >/etc/systemd/system/ipp-usb-watchdog.timer <<'UNIT'
[Unit]
Description=Check ipp-usb every 30 s
[Timer]
OnBootSec=60
OnUnitActiveSec=30
[Install]
WantedBy=timers.target
UNIT
    systemctl daemon-reload
    systemctl enable --now ipp-usb-standalone.service ipp-usb-watchdog.timer >/dev/null
  fi
  systemctl enable --now cups avahi-daemon >/dev/null
  systemctl restart avahi-daemon
}

# shellcheck disable=SC2153
ct_configure_cups() {
  local conf="${P_ETC:-/etc}/cups/cupsd.conf" tls="" other check _
  local -a flags=()
  # .prev is the state before this run. If it's still there, the last run was interrupted
  # and $conf may be half-changed, so start from .prev. Copies get their name only when
  # they are complete.
  if [[ -e $conf.prev ]]; then mv "$conf.prev" "$conf"; say "the last run was interrupted: starting from the cupsd.conf before it"; fi
  cp -p "$conf" "$conf.tmp"; mv "$conf.tmp" "$conf.prev"
  # The first original stays for good.
  if [[ ! -e $conf.before-cups-lxc ]]; then
    cp -p "$conf" "$conf.tmp"; mv "$conf.tmp" "$conf.before-cups-lxc"
    say "original kept as $conf.before-cups-lxc"
  fi
  undo() { mv "$conf.prev" "$conf"; rm -f "$conf.new"; systemctl restart cups || true; fail "$1; cupsd.conf is as it was before"; }

  # One cupsctl call: separate calls can reset each other's flags.
  mapfile -t flags < <(ct_cupsctl_flags "$P_NETWORK_ACCESS" "$P_REMOTE_ADMIN")
  say "cupsctl ${flags[*]}"
  cupsctl "${flags[@]}" || undo "cupsctl failed"

  # cupsctl only edits what it thinks has changed, and gets it wrong: --remote-any drops
  # "Order allow,deny" from the /admin locations, which opens them to everyone, and going
  # back with --no-remote-any leaves CUPS on localhost only. So write the result here:
  # port 631; / for the local network or everyone; /admin for localhost only, plus the
  # local network with --remote-admin yes.
  # The rules go right after the opening tag, because a nested <Limit> inherits only
  # what stands above it. So the file is read twice: first to see which locations ask
  # for a login (Debian 12 has none on /admin). Other locations keep their rules; they get TLS if required.
  [[ $P_ENCRYPTION != required ]] || tls="  Encryption Required"
  awk -v access="$P_NETWORK_ACCESS" -v admin="$P_REMOTE_ADMIN" -v tls="$tls" '
    { key = tolower($1) }
    key == "<location" { loc = $2; sub(/>.*/, "", loc); ours = (loc == "/" || loc ~ /^\/admin/) }

    NR == FNR {
      if (key == "</location>") loc = ""
      if (key ~ /^<limit/) limit = 1
      if (key ~ /^<\/limit/) limit = 0
      if (key == "authtype" && loc != "" && !limit) login[loc] = 1
      next
    }
    FNR == 1 { print "Port 631"; print "Browsing On" }

    key == "<location" {
      print
      if (ours) print "  Order allow,deny"
      if (loc == "/") print (access == "any" ? "  Allow all" : "  Allow @LOCAL")
      else if (ours && admin == "yes") print "  Allow @LOCAL"
      if (ours && loc != "/" && !login[loc]) { print "  AuthType Default"; print "  Require user @SYSTEM" }
      if (tls != "") print tls
      next
    }
    key == "</location>" { loc = "" }

    # Outside locations: replaced by the two lines at the top. Local sockets stay.
    loc == "" && (key == "port" || key == "browsing") { next }
    loc == "" && key == "listen" && $2 !~ /^\// { next }

    # Inside: drop what was written above.
    loc != "" && ours && key ~ /^(order|allow|deny|satisfy)$/ { next }
    loc != "" && (ours || tls != "") && key == "encryption" { next }
    { print }' "$conf" "$conf" >"$conf.new" || undo "couldn't write $conf.new"
  check="$(cupsd -t -c "$conf.new" 2>&1)" || undo "cupsd rejects the new configuration ($check)"
  chown --reference="$conf" "$conf.new"; chmod --reference="$conf" "$conf.new"
  mv "$conf.new" "$conf"
  systemctl restart cups || undo "CUPS doesn't start with the new configuration"
  # An admin may have edited the file since the last run; don't lose that.
  if cmp -s "$conf.prev" "$conf" || cmp -s "$conf.prev" "$conf.before-cups-lxc"; then rm "$conf.prev"
  else mv "$conf.prev" "$conf.before-last-change"; say "changed cupsd.conf; the version before is $conf.before-last-change"; fi

  # A more specific location overrides /, so these can be more open than --network-access.
  other="$(awk 'tolower($1) == "<location" { sub(/>.*/, "", $2); if ($2 != "/" && $2 !~ /^\/admin/) printf " %s", $2 }' "$conf")"
  [[ -z $other ]] || say "WARNING: cupsd.conf has its own access rules for$other. They override --network-access; check them."

  for _ in $(seq 15); do lpstat -r 2>/dev/null | grep -q 'is running' && break; sleep 1; done
}

# shellcheck disable=SC2153
ct_add_queue() {
  # Find the printer as CUPS sees it.
  local uri="" u ser kw="" _
  local -a uris=()
  for _ in $(seq "${P_TRIES:-15}"); do
    if [[ $P_DRIVER == ipp-usb ]]; then
      # An open port is enough: the printer's own web page may answer / with 401/404.
      if (exec 3<>/dev/tcp/127.0.0.1/60000) 2>/dev/null; then uri="ipp://localhost:60000/ipp/print"; fi
    else
      mapfile -t uris < <(lpinfo -v 2>/dev/null | awk '$2 ~ /^usb:\/\// {print $2}')
      if [[ -n $P_SERIAL ]]; then
        for u in "${uris[@]}"; do
          [[ $u == *[?\&]serial=* ]] || continue
          ser="${u#*[?&]serial=}"; ser="${ser%%&*}"
          [[ ${ser//%20/ } != "$P_SERIAL" ]] || { uri="$u"; break; }
        done
      fi
      # Some printers report another serial in their IEEE 1284 id than in the USB
      # descriptor. If CUPS can open only one printer, that's the one we passed in.
      [[ -n $uri || ${#uris[@]} -ne 1 ]] || uri="${uris[0]}"
    fi
    [[ -z $uri ]] || break
    sleep 2
  done
  [[ -n $uri ]] || fail "CUPS can't see the printer. Inside the container check 'lsusb' and 'ls -l /dev/bus/usb/*/*' (the printer's node must be owned by root:lp)."
  say "device $uri"

  local model="$P_MODEL" hint="" matches
  if [[ $model == auto ]]; then
    if [[ $P_DRIVER == ipp-usb ]]; then
      model=everywhere
    else
      # usb://Brother/HL-1110%20series?serial=X → "HL-1110"
      hint="$(sed -E 's#^usb://[^/]+/([^?]+).*#\1#; s#%20# #g; s# series$##' <<<"$uri")"
      # Prefer a PPD of the chosen driver; its name is in the PPD's name or description.
      [[ $P_DRIVER == none ]] || kw="$P_DRIVER"
      matches="$(lpinfo -m 2>/dev/null | grep -iF -- "$hint")" || true
      model="$(grep -i -m1 -- "$kw" <<<"$matches" | cut -d' ' -f1)" || true
      [[ -n $model ]] || model="$(head -n1 <<<"$matches" | cut -d' ' -f1)"
      [[ -n $model ]] || fail "no installed driver matches '$hint'. List: 'lpinfo -m'; re-run with --driver/--model."
    fi
  fi
  say "model $model"

  lpadmin -p "$P_QUEUE" -E -v "$uri" -m "$model" -o printer-is-shared=true -o media="$P_PAPER"
  lpadmin -d "$P_QUEUE"
  systemctl restart avahi-daemon
  say "queue $P_QUEUE ready"
}

# shellcheck disable=SC2329  # helpers are called through chk
ct_verify() {
  set -uo pipefail
  export LC_ALL=C
  local pass=0 failed=0 ips conf="${P_ETC:-/etc}/cups/cupsd.conf"
  ips=" $(hostname -I) "
  chk() {
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then pass=$((pass + 1)); printf '    ✓ %s\n' "$desc"
    else failed=$((failed + 1)); printf '    ✗ %s\n' "$desc"; fi
  }
  on_lan()    { ss -tln | awk '{print $4}' | grep -Eq '^(\*|0\.0\.0\.0|\[::\]):631$'; }
  enabled()   { lpstat -p "$P_QUEUE" | grep -q 'enabled since'; }
  # "not accepting" contains "accepting", so match the field, not a substring.
  accepting() { lpstat -a "$P_QUEUE" | awk -v p="$P_QUEUE" '$1==p && $2=="accepting" {f=1} END{exit !f}'; }
  shared()    { lpoptions -p "$P_QUEUE" | tr ' ' '\n' | grep -qx 'printer-is-shared=true'; }
  # Only this container's records (by address) for this queue (by CUPS's rp= key).
  # avahi-browse sometimes never returns, even with -t, so it gets a time limit.
  # Being cut off isn't a failure (pipefail): the record has been printed by then.
  own()       { { timeout -k 2 5 avahi-browse -rtp _ipp._tcp 2>/dev/null || true; } \
                  | awk -F';' -v ips="$ips" '$1=="=" && index(ips, " " $8 " ")' \
                  | grep -F "\"rp=printers/$P_QUEUE\""; }
  record()    { local _; for _ in $(seq 6); do own | grep -q -- "$1" && return 0; sleep 1; done; return 1; }
  advertised() { record .; }
  airprint()  { record '"URF='; }
  # The LAN address, because CUPS always lets localhost in.
  local lan="" ip
  for ip in $ips; do [[ $ip != *.*.*.* ]] || { lan="$ip"; break; }; done
  http() { curl -s --noproxy '*' -m 10 -o /dev/null -w '%{http_code}' "$@"; }
  admin_closed() { [[ -n $lan && "$(http "http://$lan:631/admin/conf/cupsd.conf")" == 403 && "$(http "http://$lan:631/admin")" == 403 ]]; }
  conf_has()     { grep -Eiq "^[[:space:]]*$1[[:space:]]*\$" "$conf"; }
  lan_only()     { conf_has 'Allow @LOCAL' && ! conf_has '(Allow|Allow from) all'; }
  # The access rules of the /admin locations: never more than the local network.
  admin_lan()    { ! awk '/<Location \/admin/{f=1} f; /<\/Location>/{f=0}' "$conf" | grep -Eiq 'Allow +(from +)?all' \
                     && [[ "$(http "http://$lan:631/admin/conf/cupsd.conf")" =~ ^(401|426)$ ]]; }
  tls_only()     { [[ -n $lan && "$(http -X POST -H 'Content-Type: application/ipp' --data-binary x "http://$lan:631/printers/$P_QUEUE")" == 426 ]]; }
  no_browsed()   { ! systemctl is-active --quiet cups-browsed; }
  updates_on()   { apt-config dump APT::Periodic::Unattended-Upgrade | grep -q '"1"' && systemctl is-active --quiet apt-daily-upgrade.timer; }
  chk "cups active"                    systemctl is-active --quiet cups
  chk "avahi-daemon active"            systemctl is-active --quiet avahi-daemon
  chk "CUPS listens on the LAN (:631)" on_lan
  chk "queue enabled"                  enabled
  chk "queue accepts jobs"             accepting
  chk "queue shared"                   shared
  chk "advertised over Bonjour"        advertised
  chk "AirPrint TXT record (URF)"      airprint
  chk "cups-browsed not running"       no_browsed
  chk "printed documents not kept"     conf_has 'PreserveJobFiles No'
  if [[ $P_REMOTE_ADMIN == yes ]]; then chk "admin pages: local network, with a password" admin_lan
  else chk "admin pages closed to the network" admin_closed; fi
  [[ $P_NETWORK_ACCESS == any ]] || chk "only the local network can print"  lan_only
  [[ $P_ENCRYPTION != required ]] || chk "print jobs without TLS refused"   tls_only
  [[ $P_AUTO_UPDATES != yes ]]   || chk "automatic security updates on"     updates_on
  printf '    %d passed, %d failed\n' "$pass" "$failed"
  (( failed == 0 ))
}

ct_plan() {
  local -a pkgs=() flags=()
  mapfile -t pkgs < <(ct_package_list "$DRIVER" "$AUTO_UPDATES")
  mapfile -t flags < <(ct_cupsctl_flags "$NETWORK_ACCESS" "$REMOTE_ADMIN")
  printf '    [dry-run] inside container %s:\n' "$CTID"
  printf '        mask cups-browsed\n'
  if [[ $AUTO_UPDATES == yes ]]; then
    printf '        apt-get upgrade; turn on automatic security updates (/etc/apt/apt.conf.d/52cups-lxc-updates)\n'
  elif (( EXISTING )); then
    printf '        turn automatic updates off if this script turned them on (/etc/apt/apt.conf.d/52cups-lxc-updates)\n'
  fi
  printf '        apt-get install --no-install-recommends %s\n' "${pkgs[*]}"
  printf '        /etc/avahi/avahi-daemon.conf: comment out rlimit-nproc, enable-wide-area=no\n'
  [[ $DRIVER != ipp-usb ]] || printf '        systemd units ipp-usb-standalone.service + ipp-usb-watchdog.timer\n'
  printf '        cupsctl %s\n' "${flags[*]}"
  printf '        keep the earlier /etc/cups/cupsd.conf next to it (.before-cups-lxc, .before-last-change)\n'
  printf '        /etc/cups/cupsd.conf: port 631, / from %s; /admin from localhost%s%s\n' \
    "$([[ $NETWORK_ACCESS == any ]] && echo everywhere || echo 'the local network')" \
    "$([[ $REMOTE_ADMIN == yes ]] && echo ' and the local network' || echo ' only')" \
    "$([[ $ENCRYPTION == required ]] && echo '; Encryption Required everywhere' || true)"
  printf '        lpadmin -p %s -E -v <printer URI%s> -m %s -o printer-is-shared=true -o media=%s\n' \
    "$QUEUE" "${P_SERIAL:+, matched by serial}" "$MODEL" "$PAPER"
  printf '        lpadmin -d %s; restart avahi-daemon\n' "$QUEUE"
}

ct_run() {  # ct_run <function>: run one of the ct_* functions inside the container
  local fn="$1"
  local -a env=(
    "P_QUEUE=$QUEUE" "P_DRIVER=$DRIVER" "P_MODEL=$MODEL" "P_PAPER=$PAPER" "P_SERIAL=$P_SERIAL"
    "P_NETWORK_ACCESS=$NETWORK_ACCESS" "P_REMOTE_ADMIN=$REMOTE_ADMIN"
    "P_ENCRYPTION=$ENCRYPTION" "P_AUTO_UPDATES=$AUTO_UPDATES"
  )
  if (( DRY_RUN )); then
    printf '    [dry-run] pct exec %s -- env %s bash -c <%s>\n' "$CTID" "${env[*]}" "$fn"
    [[ $fn != ct_provision ]] || ct_plan
    return 0
  fi
  pct_exec env "${env[@]}" bash -c "$(declare -f "${CT_FUNCS[@]}"); $fn" 2>&1 | printable
}

summary() {
  local ips=""
  (( DRY_RUN )) || ips="$(pct_exec hostname -I 2>/dev/null | awk '{print $1}')" || true
  [[ $ips =~ ^[0-9A-Fa-f.:]+$ ]] || ips=""
  [[ $ips != *:* ]] || ips="[$ips]"
  cat <<EOF

  Done. Container $CTID ($CT_HOSTNAME), queue "$QUEUE".
    AirPrint:  shows up on iPhone/iPad/Mac as "$QUEUE @ $CT_HOSTNAME"
    CUPS UI:   https://${ips:-<container-ip>}:631  (admin pages: $([[ $REMOTE_ADMIN == yes ]] && echo "local network, with a password" || echo "closed"))
    Shell:     pct enter $CTID
  Next: reserve ${ips:-its} address for the container's MAC on your router,
  and add the container to your backup job.
EOF
}

main() {
  parse_args "$@"
  validate
  preflight
  log "USB printers on this host"
  select_printer
  fill_defaults
  if interactive; then
    local rc=0
    whiptail --title "cups-lxc $VERSION" --yes-button "Defaults" --no-button "Advanced" \
      --yesno "$(plan)" 24 100 || rc=$?
    case $rc in 0) ;; 1) advanced_dialog ;; *) die "cancelled" ;; esac   # 255 = Esc
    validate
    fill_defaults
    (( DRY_RUN )) || whiptail --title "cups-lxc" --yesno "Go ahead?$(plan)" 24 100 || die "cancelled"
  fi
  plan
  if (( ! DRY_RUN && ! ASSUME_YES )) && ! interactive; then
    die "no terminal to confirm on: re-run with --yes (or --dry-run first)"
  fi

  (( EXISTING )) || create_ct
  hint_on_failure
  passthrough
  start_ct
  log "Set up CUPS inside the container"
  ct_run ct_provision || die "setup inside container $CTID failed (see the [ct] lines above)"
  log "Verify"
  if ct_run ct_verify; then
    if (( DRY_RUN )); then log "Dry run complete: nothing was changed."; else summary; fi
  else
    die "some checks failed. Debug: pct enter $CTID; journalctl -u cups -u avahi-daemon; /var/log/cups/error_log"
  fi
}

# Run main only when executed, not when sourced (the tests source this file).
# BASH_SOURCE is unset for bash -c "$(curl ...)" and curl ... | bash.
if [[ ${BASH_SOURCE[0]:-$0} == "$0" ]]; then main "$@"; fi
