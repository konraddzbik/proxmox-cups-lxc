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

VERSION="0.1.0"

# Paths, overridable so the tests can point them at a scratch directory.
SYSFS_USB="${SYSFS_USB:-/sys/bus/usb/devices}"
UDEV_DIR="${UDEV_DIR:-/etc/udev/rules.d}"
LXC_CONF_DIR="${LXC_CONF_DIR:-/etc/pve/lxc}"

# ---------------------------------------------------------------- defaults ---
# Precedence: command-line flag > CUPS_LXC_* environment variable > default below.
# (Prefixed so a stray PRINTER, IP or DISK in root's environment can't leak in.)
CTID="${CUPS_LXC_CTID:-}"
CT_HOSTNAME="${CUPS_LXC_HOSTNAME:-printserver}"
STORAGE="${CUPS_LXC_STORAGE:-}"                       # rootfs storage; empty = auto
TEMPLATE_STORAGE="${CUPS_LXC_TEMPLATE_STORAGE:-local}"
TEMPLATE="${CUPS_LXC_TEMPLATE:-}"                     # empty = newest debian-12/13-standard
BRIDGE="${CUPS_LXC_BRIDGE:-vmbr0}"
VLAN="${CUPS_LXC_VLAN:-}"
IP="${CUPS_LXC_IP:-dhcp}"                             # dhcp or CIDR, e.g. 192.168.0.6/24
GW="${CUPS_LXC_GW:-}"
CORES="${CUPS_LXC_CORES:-1}"
MEMORY="${CUPS_LXC_MEMORY:-512}"                      # MiB
DISK="${CUPS_LXC_DISK:-4}"                            # GiB
SSH_KEY_FILE="${CUPS_LXC_SSH_KEY:-}"
PRINTER="${CUPS_LXC_PRINTER:-}"                       # vvvv:pppp; empty = detect
QUEUE="${CUPS_LXC_QUEUE:-}"                           # empty = derived from the printer
DRIVER="${CUPS_LXC_DRIVER:-auto}"                     # auto|brlaser|hpcups|splix|gutenprint|ipp-usb|none
MODEL="${CUPS_LXC_MODEL:-auto}"                       # auto|everywhere|<PPD name from lpinfo -m>
PAPER="${CUPS_LXC_PAPER:-A4}"
NETWORK_ACCESS="${CUPS_LXC_NETWORK_ACCESS:-local}"    # local|any
REMOTE_ADMIN="${CUPS_LXC_REMOTE_ADMIN:-no}"           # no|yes
ROOT_UID="${CUPS_LXC_ROOT_UID:-100000}"               # host uid of the container's root (default idmap)
ASSUME_YES=0 DRY_RUN=0 EXISTING=0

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

usage() {
  cat <<EOF
cups-lxc.sh $VERSION: CUPS + AirPrint in a Proxmox LXC container, with USB printer passthrough.

Usage: bash cups-lxc.sh [options]

Container
  --ctid N              container id (default: next free id)
  --hostname NAME       hostname, also the Bonjour name (default: printserver)
  --storage NAME        storage for the root disk (default: local-lvm/local-zfs/first rootdir storage)
  --template-storage N  storage that holds templates (default: local)
  --template FILE       template file name (default: newest debian-12/13-standard)
  --bridge NAME         network bridge (default: vmbr0)
  --vlan TAG            VLAN tag
  --ip dhcp|CIDR        address (default: dhcp; reserve it on the router)
  --gw ADDR             gateway, needed with a static --ip
  --cores N  --memory MiB  --disk GiB   (default: 1, 512, 4)
  --ssh-key FILE        public key(s) for root in the container (default: none; use 'pct enter')

Printer
  --printer VID:PID     USB printer to pass through (default: the only one found, or ask)
  --queue NAME          CUPS queue name (default: from the printer model)
  --driver NAME         auto|brlaser|hpcups|splix|gutenprint|ipp-usb|none (default: auto)
  --model NAME          auto|everywhere|<PPD from 'lpinfo -m'> (default: auto)
  --paper SIZE          default media (default: A4)
  --network-access V    who may print: local (LAN only, default) | any
  --remote-admin V      CUPS admin pages over the network: no (default) | yes

Run
  --existing            re-run passthrough + setup on the existing container --ctid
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
      --network-access|--remote-admin)
        need="$1"; (( $# >= 2 )) || die "$need needs a value"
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
        esac
        shift 2 ;;
      --existing) EXISTING=1; shift ;;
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
  [[ -z $CTID || $CTID =~ ^[1-9][0-9]{2,8}$ ]]       || die "--ctid '$CTID': a number from 100"
  [[ $CT_HOSTNAME =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "--hostname '$CT_HOSTNAME': lowercase letters, digits, '-'"
  [[ -z $STORAGE || $STORAGE =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die "--storage '$STORAGE' is not a storage id"
  [[ $TEMPLATE_STORAGE =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die "--template-storage '$TEMPLATE_STORAGE' is not a storage id"
  [[ -z $TEMPLATE || $TEMPLATE =~ ^[A-Za-z0-9][A-Za-z0-9_.+-]*\.tar\.(gz|xz|zst)$ ]] || die "--template '$TEMPLATE' is not a template file name"
  [[ $BRIDGE =~ ^[A-Za-z0-9_.-]{1,15}$ ]]            || die "--bridge '$BRIDGE' is not an interface name"
  [[ -z $VLAN || ($VLAN =~ ^[0-9]{1,4}$ && $VLAN -ge 1 && $VLAN -le 4094) ]] || die "--vlan '$VLAN': 1-4094"
  [[ $IP == dhcp || $IP =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] || die "--ip '$IP': 'dhcp' or an IPv4 CIDR like 192.168.0.6/24"
  [[ -z $GW || $GW =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "--gw '$GW' is not an IPv4 address"
  [[ $IP == dhcp || -n $GW ]]                         || die "a static --ip needs --gw"
  [[ $CORES =~ ^[1-9][0-9]?$ ]]                       || die "--cores '$CORES': 1-99"
  [[ $MEMORY =~ ^[0-9]+$ && $MEMORY -ge 128 ]]        || die "--memory '$MEMORY': MiB, at least 128"
  [[ $DISK =~ ^[0-9]+$ && $DISK -ge 2 ]]              || die "--disk '$DISK': GiB, at least 2"
  [[ -z $SSH_KEY_FILE || -r $SSH_KEY_FILE ]]          || die "--ssh-key '$SSH_KEY_FILE' is not readable"
  [[ -z $PRINTER || $PRINTER =~ ^[0-9a-f]{4}:[0-9a-f]{4}$ ]] || die "--printer '$PRINTER': VID:PID in lowercase hex, e.g. 04f9:0054 (see lsusb)"
  [[ -z $QUEUE || $QUEUE =~ ^[A-Za-z0-9_.-]{1,127}$ ]] || die "--queue '$QUEUE': letters, digits, '_', '.', '-'"
  [[ $DRIVER =~ ^(auto|brlaser|hpcups|splix|gutenprint|ipp-usb|none)$ ]] || die "--driver '$DRIVER' is not one of auto|brlaser|hpcups|splix|gutenprint|ipp-usb|none"
  [[ $MODEL =~ ^(auto|everywhere|[A-Za-z0-9_.:/+-]+)$ ]] || die "--model '$MODEL' is not a valid model"
  [[ $PAPER =~ ^[A-Za-z0-9_.-]+$ ]]                   || die "--paper '$PAPER' is not a media name"
  [[ $NETWORK_ACCESS =~ ^(local|any)$ ]]              || die "--network-access must be 'local' or 'any'"
  [[ $REMOTE_ADMIN =~ ^(yes|no)$ ]]                   || die "--remote-admin must be 'yes' or 'no'"
  [[ $ROOT_UID =~ ^[0-9]+$ ]]                         || die "ROOT_UID '$ROOT_UID' is not a number"
  (( ! EXISTING )) || [[ -n $CTID ]]                  || die "--existing needs --ctid"
}

preflight() {
  local t
  (( BASH_VERSINFO[0] >= 4 )) || die "bash 4+ needed"
  for t in pct pveam pvesh pvesm udevadm; do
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

P_ID="" P_IPP=0 P_MAKE="" P_PRODUCT="" P_SERIAL=""
select_printer() {
  local -a found=() items=()
  local line choice id mk pr
  mapfile -t found < <(list_printers)
  (( ${#found[@]} )) || die "no USB printer found on this host. Plug it in, power it on, and check 'lsusb'."

  if [[ -n $PRINTER ]]; then
    for line in "${found[@]}"; do [[ ${line%%|*} == "$PRINTER" ]] && choice="$line" && break; done
    [[ -n ${choice:-} ]] || die "printer $PRINTER not found. USB printers on this host: $(printf '%s ' "${found[@]%%|*}")"
  elif (( ${#found[@]} == 1 )); then
    choice="${found[0]}"
  elif interactive; then
    for line in "${found[@]}"; do
      IFS='|' read -r id _ mk pr _ <<<"$line"
      items+=("$id" "$mk $pr" OFF)
    done
    items[2]=ON
    choice="$(whiptail --title "cups-lxc" --radiolist "Several USB printers found. Which one goes to the container?" \
      16 70 6 "${items[@]}" 3>&1 1>&2 2>&3)" || die "cancelled"
    for line in "${found[@]}"; do [[ ${line%%|*} == "$choice" ]] && choice="$line" && break; done
  else
    die "several USB printers found; pick one with --printer: $(printf '%s ' "${found[@]%%|*}")"
  fi
  IFS='|' read -r P_ID P_IPP P_MAKE P_PRODUCT P_SERIAL <<<"$choice"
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

pick_template() {
  local t
  t="$(pveam available --section system 2>/dev/null | awk '{print $2}' \
        | grep -E '^debian-1[23]-standard_.*_amd64\.tar\.(zst|xz|gz)$' | sort -V | tail -n1)" || true
  [[ -n $t ]] || die "no Debian 12/13 template in 'pveam available' (run 'pveam update', or pass --template)"
  echo "$t"
}

# Runs before and again after the Advanced dialog, which can change any of these.
fill_defaults() {
  local h
  if (( EXISTING )); then
    [[ -f $LXC_CONF_DIR/$CTID.conf ]] || die "container $CTID not found ($LXC_CONF_DIR/$CTID.conf)"
    h="$(conf_get "$LXC_CONF_DIR/$CTID.conf" hostname)"
    [[ -z $h ]] || CT_HOSTNAME="$h"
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
    QUEUE="$(tr ' ' '_' <<<"$base" | tr -cd 'A-Za-z0-9_.-')"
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
  CUPS:    network access $NETWORK_ACCESS, remote admin $REMOTE_ADMIN
  Host:    udev rule $UDEV_DIR/70-cups-lxc-$CTID.rules (printer owned by the container's root),
           /dev/bus/usb bind-mounted into the container

EOF
}

# ------------------------------------------------------------- host steps ---
# A container config is "key: value" lines, then optional [snapshot] and
# [pve:pending] sections. Only the part before the first "[" is the running config.
conf_main() { if [[ -f $1 ]]; then awk '/^\[/{exit} {print}' "$1"; fi; }
conf_get()  { conf_main "$1" | awk -v k="$2:" '$1==k {sub(/^[^:]*: */, ""); print; exit}'; }
conf_insert() {  # conf_insert <file> <line>: add a line at the end of the main section
  local file="$1" line="$2" tmp
  if (( DRY_RUN )); then
    printf '    [dry-run] add to %s (main section):\n        %s\n' "$file" "$line"; return
  fi
  if ! grep -q '^\[' "$file" 2>/dev/null; then printf '%s\n' "$line" >>"$file"; return; fi
  tmp="$(mktemp)"
  awk -v l="$line" '!done && /^\[/ {print l; done=1} {print}' "$file" >"$tmp"
  cat "$tmp" >"$file"   # rewrite in place rather than mv: /etc/pve is a cluster filesystem
  rm -f "$tmp"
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
  local conf="$LXC_CONF_DIR/$CTID.conf" rule="$UDEV_DIR/70-cups-lxc-$CTID.rules" restart=0
  local vid="${PRINTER%%:*}" pid="${PRINTER##*:}"
  if conf_main "$conf" | grep -q '^lxc\.idmap'; then
    warn "$conf has a custom lxc.idmap; the udev rule assumes the container's root is host uid $ROOT_UID (set CUPS_LXC_ROOT_UID if not)"
  fi
  # Proxmox writes "unprivileged: 1" for unprivileged containers and omits the key
  # for privileged ones. A container we're about to create is unprivileged.
  if (( EXISTING )) && [[ "$(conf_get "$conf" unprivileged)" != 1 ]]; then
    ROOT_UID=0; warn "container $CTID is privileged: the printer goes to host root:lp"
  fi

  # The printer's device node belongs to the container's root (and its 'lp' group,
  # gid 7 inside), so CUPS in the container can open it and nothing else can.
  local lp_gid=$(( ROOT_UID == 0 ? 7 : ROOT_UID + 7 ))
  write_file "$rule" "# Managed by cups-lxc.sh: USB printer $PRINTER for container $CTID
SUBSYSTEM==\"usb\", ENV{DEVTYPE}==\"usb_device\", ATTR{idVendor}==\"$vid\", ATTR{idProduct}==\"$pid\", OWNER=\"$ROOT_UID\", GROUP=\"$lp_gid\", MODE=\"0660\""
  run udevadm control --reload
  run udevadm trigger --subsystem-match=usb --attr-match="idVendor=$vid" --attr-match="idProduct=$pid"

  # Bind the whole /dev/bus/usb, not one device node: the node's number changes
  # every time the printer is unplugged or power-cycled. The udev rule above decides
  # which node the container may actually open.
  local -a lines=("lxc.cgroup2.devices.allow: c 189:* rwm"
                  "lxc.mount.entry: /dev/bus/usb dev/bus/usb none bind,optional,create=dir")
  local l
  for l in "${lines[@]}"; do
    if conf_main "$conf" | grep -qxF "$l"; then ok "already in $conf: ${l%%:*}"
    else conf_insert "$conf" "$l"; restart=1; fi
  done
  NEEDS_RESTART=$restart
}

start_ct() {
  log "Start"
  if (( EXISTING )); then
    if [[ "$(pct status "$CTID" 2>/dev/null)" == *running* ]]; then
      (( ! NEEDS_RESTART )) || run pct reboot "$CTID"
    else
      run pct start "$CTID"
    fi
  else
    run pct start "$CTID"
  fi
  (( ! DRY_RUN )) || return 0
  local _
  for _ in $(seq 30); do
    pct exec "$CTID" -- getent ahostsv4 deb.debian.org >/dev/null 2>&1 && { ok "network up"; return 0; }
    sleep 2
  done
  die "container $CTID has no network/DNS after 60 s (check bridge, DHCP, gateway)"
}

# ------------------------------------------------- inside the container ---
# These functions are shipped into the container with `declare -f` and run there
# by `pct exec`. Their only inputs are the P_* variables, validated above.
# shellcheck disable=SC2153  # P_* come from the environment set by ct_run
ct_provision() {
  set -euo pipefail
  export LC_ALL=C DEBIAN_FRONTEND=noninteractive
  say() { printf '    [ct] %s\n' "$*"; }
  fail() { printf '    [ct] ERROR: %s\n' "$*" >&2; exit 1; }

  local -a pkgs=(cups cups-filters avahi-daemon avahi-utils curl usbutils)
  local kw=""
  case "$P_DRIVER" in
    brlaser)    pkgs+=(printer-driver-brlaser);    kw=brlaser ;;
    hpcups)     pkgs+=(printer-driver-hpcups);     kw=hpcups ;;
    splix)      pkgs+=(printer-driver-splix);      kw=splix ;;
    gutenprint) pkgs+=(printer-driver-gutenprint); kw=gutenprint ;;
    ipp-usb)    pkgs+=(ipp-usb) ;;
  esac
  say "installing ${pkgs[*]}"
  apt-get update -qq
  apt-get install -y -qq "${pkgs[@]}" >/dev/null

  # avahi-daemon's nproc limit counts processes of the shared uid range in an
  # unprivileged container and can stop it from starting.
  local avahi_conf=/etc/avahi/avahi-daemon.conf
  [[ ! -f $avahi_conf ]] || sed -i 's/^rlimit-nproc=/#rlimit-nproc=/' "$avahi_conf"

  # cups-browsed (a Recommends of cups) would add its own queues for IPP printers it
  # finds, including the one ipp-usb publishes on localhost. One queue is enough.
  systemctl disable --now cups-browsed.service >/dev/null 2>&1 || true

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

  # One cupsctl call: separate calls can reset each other's flags.
  local -a flags=(--share-printers WebInterface=Yes PreserveJobHistory=3600)
  [[ $P_NETWORK_ACCESS == any ]] && flags+=(--remote-any) || flags+=(--no-remote-any)
  [[ $P_REMOTE_ADMIN == yes ]] && flags+=(--remote-admin) || flags+=(--no-remote-admin)
  say "cupsctl ${flags[*]}"
  cupsctl "${flags[@]}"
  local _
  for _ in $(seq 15); do lpstat -r 2>/dev/null | grep -q 'is running' && break; sleep 1; done

  # Find the printer as CUPS sees it.
  local uri="" u
  local -a uris=()
  for _ in $(seq "${P_TRIES:-15}"); do
    if [[ $P_DRIVER == ipp-usb ]]; then
      # An open port is enough: the printer's own web page may answer / with 401/404.
      if (exec 3<>/dev/tcp/127.0.0.1/60000) 2>/dev/null; then uri="ipp://localhost:60000/ipp/print"; fi
    else
      mapfile -t uris < <(lpinfo -v 2>/dev/null | awk '$2 ~ /^usb:\/\// {print $2}')
      if [[ -n $P_SERIAL ]]; then
        for u in "${uris[@]}"; do [[ $u == *"serial=$P_SERIAL"* ]] && uri="$u" && break; done
      fi
      [[ -n $uri || ${#uris[@]} -ne 1 ]] || uri="${uris[0]}"
    fi
    [[ -z $uri ]] || break
    sleep 2
  done
  [[ -n $uri ]] || fail "CUPS can't see the printer. Inside the container check 'lsusb' and 'ls -l /dev/bus/usb/*/*' (the printer's node must be owned by root:lp)."
  say "device $uri"

  local model="$P_MODEL" hint=""
  if [[ $model == auto ]]; then
    if [[ $P_DRIVER == ipp-usb ]]; then
      model=everywhere
    else
      # usb://Brother/HL-1110%20series?serial=X → "HL-1110"
      hint="$(sed -E 's#^usb://[^/]+/([^?]+).*#\1#; s#%20# #g; s# series$##' <<<"$uri")"
      model="$(lpinfo -m 2>/dev/null | grep -iF -- "$hint" | { [[ -n $kw ]] && grep -i -- "$kw" || cat; } | awk '{print $1; exit}')" || true
      [[ -n $model ]] || model="$(lpinfo -m 2>/dev/null | grep -iF -- "$hint" | awk '{print $1; exit}')" || true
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
  local pass=0 failed=0 ips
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
  own()       { avahi-browse -rtp _ipp._tcp 2>/dev/null \
                  | awk -F';' -v ips="$ips" '$1=="=" && index(ips, " " $8 " ")' \
                  | grep -F "\"rp=printers/$P_QUEUE\""; }
  advertised() { local _; for _ in $(seq 10); do own | grep -q . && return 0; sleep 1; done; return 1; }
  airprint()  { own | grep -q '"URF='; }
  chk "cups active"                    systemctl is-active --quiet cups
  chk "avahi-daemon active"            systemctl is-active --quiet avahi-daemon
  chk "CUPS listens on the LAN (:631)" on_lan
  chk "queue enabled"                  enabled
  chk "queue accepts jobs"             accepting
  chk "queue shared"                   shared
  chk "advertised over Bonjour"        advertised
  chk "AirPrint TXT record (URF)"      airprint
  printf '    %d passed, %d failed\n' "$pass" "$failed"
  (( failed == 0 ))
}

ct_plan() {
  local plist="cups cups-filters avahi-daemon avahi-utils curl usbutils"
  case "$DRIVER" in
    brlaser|hpcups|splix|gutenprint) plist+=" printer-driver-$DRIVER" ;;
    ipp-usb) plist+=" ipp-usb" ;;
  esac
  printf '    [dry-run] inside container %s:\n' "$CTID"
  printf '        apt-get install %s\n' "$plist"
  printf '        comment out rlimit-nproc in /etc/avahi/avahi-daemon.conf; disable cups-browsed\n'
  [[ $DRIVER != ipp-usb ]] || printf '        systemd units ipp-usb-standalone.service + ipp-usb-watchdog.timer\n'
  printf '        cupsctl --share-printers WebInterface=Yes PreserveJobHistory=3600 --%sremote-any --%sremote-admin\n' \
    "$([[ $NETWORK_ACCESS == any ]] || echo no-)" "$([[ $REMOTE_ADMIN == yes ]] || echo no-)"
  printf '        lpadmin -p %s -E -v <printer URI, matched by serial> -m %s -o printer-is-shared=true -o media=%s\n' \
    "$QUEUE" "$MODEL" "$PAPER"
  printf '        lpadmin -d %s; restart avahi-daemon\n' "$QUEUE"
}

ct_run() {  # ct_run <function>: run one of the ct_* functions inside the container
  local fn="$1"
  local -a env=(
    "P_QUEUE=$QUEUE" "P_DRIVER=$DRIVER" "P_MODEL=$MODEL" "P_PAPER=$PAPER" "P_SERIAL=$P_SERIAL"
    "P_NETWORK_ACCESS=$NETWORK_ACCESS" "P_REMOTE_ADMIN=$REMOTE_ADMIN"
  )
  if (( DRY_RUN )); then
    printf '    [dry-run] pct exec %s -- env %s bash -c <%s>\n' "$CTID" "${env[*]}" "$fn"
    [[ $fn != ct_provision ]] || ct_plan
    return 0
  fi
  pct exec "$CTID" -- env "${env[@]}" bash -c "$(declare -f "$fn"); $fn"
}

summary() {
  local ips=""
  (( DRY_RUN )) || ips="$(pct exec "$CTID" -- hostname -I 2>/dev/null | awk '{print $1}')" || true
  cat <<EOF

  Done. Container $CTID ($CT_HOSTNAME), queue "$QUEUE".
    AirPrint:  shows up on iPhone/iPad/Mac as "$QUEUE @ $CT_HOSTNAME"
    CUPS UI:   https://${ips:-<container-ip>}:631  (read-only from the LAN unless --remote-admin yes)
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
    if ! whiptail --title "cups-lxc $VERSION" --yes-button "Defaults" --no-button "Advanced" \
         --yesno "$(plan)" 22 100; then
      advanced_dialog
    fi
    validate
    fill_defaults
    (( DRY_RUN )) || whiptail --title "cups-lxc" --yesno "Go ahead?$(plan)" 22 100 || die "cancelled"
  fi
  plan
  if (( ! DRY_RUN && ! ASSUME_YES )) && ! interactive; then
    die "no terminal to confirm on: re-run with --yes (or --dry-run first)"
  fi

  (( EXISTING )) || create_ct
  NEEDS_RESTART=0
  passthrough
  start_ct
  local again="re-run with --existing --ctid $CTID (plus your printer/driver flags), not as a new container"
  log "Set up CUPS inside the container"
  ct_run ct_provision || die "setup inside container $CTID failed (see the [ct] lines above). Fix the cause, then $again."
  log "Verify"
  if ct_run ct_verify; then
    if (( DRY_RUN )); then log "Dry run complete: nothing was changed."; else summary; fi
  else
    die "some checks failed. Debug: pct enter $CTID; journalctl -u cups -u avahi-daemon; /var/log/cups/error_log. Then $again."
  fi
}

# Run main only when executed, not when sourced (the tests source this file).
if [[ ${BASH_SOURCE[0]} == "$0" || -z ${BASH_SOURCE[0]:-} ]]; then main "$@"; fi
