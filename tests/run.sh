#!/usr/bin/env bash
# Hermetic tests for cups-lxc.sh. The Proxmox tools (pct, pveam, pvesh, pvesm,
# udevadm) are stubs that read their output from FX_* variables and log every
# state-changing call; /sys, /etc/udev and /etc/pve point at a scratch directory.
# Nothing here needs Proxmox, root or a printer. Needs Linux (flock, GNU tools), bash 4.1+.
#
# Usage: tests/run.sh
# shellcheck disable=SC2016  # single quotes on purpose: code for bash -c, hostile strings
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0 fail=0

# --- stubs ------------------------------------------------------------------
STUBS="$WORK/stubs"; mkdir -p "$STUBS"
cat >"$STUBS/_stub" <<'STUB'
#!/usr/bin/env bash
# pct exec is started from an empty environment, so the fixtures come from a file.
leaked="${SECRET_TOKEN:-}"
source "$(dirname "$0")/fx.env"
name="$(basename "$0")"
log() { printf '%s %s\n' "$name" "$*" >>"$FX_CALLS"; }
case "$name" in
  pvesh)
    if [[ ${3:-} == --vmid ]]; then
      [[ " ${FX_TAKEN:-} " == *" $4 "* ]] && { echo "vmid $4 already in use" >&2; exit 2; }
      echo "$4"
    else echo "${FX_NEXTID:-110}"; fi ;;
  pvesm) printf '%b' "${FX_PVESM:-}" ;;
  pveam)
    case "$1" in
      available) printf '%b' "${FX_PVEAM_AVAIL:-}" ;;
      list)      printf '%b' "${FX_PVEAM_LIST:-}" ;;
      *)         log "$@" ;;
    esac ;;
  pct)
    case "$1" in
      status) printf '%s\n' "${FX_PCT_STATUS:-status: stopped}" ;;
      exec)
        shift 2; [[ $1 == -- ]] && shift
        case "$*" in
          *ct_verify*)    log exec ct_verify; exit "${FX_VERIFY_RC:-0}" ;;
          *ct_provision*) log exec ct_provision
                          [[ "$*" == *"lpadmin -p"* ]] || exit 99   # the function body must travel along
                          printf '%s\n' "$@" | grep '^P_' >"$FX_ENVDUMP"
                          printf '    [ct] \033]0;evil\007 \302\2330m ✓ done\n'
                          exit "${FX_PROVISION_RC:-0}" ;;
          *getent*)       [[ -z $leaked ]] || log LEAKED; exit 0 ;;
          "test -d /dev/bus/usb") exit "${FX_USBDIR_RC:-0}" ;;
          *"hostname -I"*) printf '%b\n' "${FX_IPS:-192.168.0.50 fd00::50}" ;;
          *)              log exec "$*" ;;
        esac ;;
      create) log "$@"; [[ ${FX_CREATE_RC:-0} == 0 ]] || exit "$FX_CREATE_RC"
              printf 'arch: amd64\nunprivileged: 1\n' >"$FX_PVE/$2.conf" ;;
      *) log "$@" ;;
    esac ;;
  *) log "$@" ;;   # udevadm
esac
STUB
chmod +x "$STUBS/_stub"
for c in pvesh pvesm pveam pct udevadm; do ln -s _stub "$STUBS/$c"; done

# --- fake sysfs -------------------------------------------------------------
usbdev() {  # usbdev <sysroot> <name> <vid> <pid> <class> <protocol> <manufacturer> <product> <serial>
  local d="$1/$2"
  mkdir -p "$d/$2:1.0"
  echo "$3" >"$d/idVendor"; echo "$4" >"$d/idProduct"
  echo "$7" >"$d/manufacturer"; echo "$8" >"$d/product"; [[ -z $9 ]] || echo "$9" >"$d/serial"
  echo "$5" >"$d/$2:1.0/bInterfaceClass"; echo "$6" >"$d/$2:1.0/bInterfaceProtocol"
}
SYS_ONE="$WORK/sys-one"; SYS_TWO="$WORK/sys-two"; SYS_NONE="$WORK/sys-none"
usbdev "$SYS_ONE" usb1 1d6b 0002 09 00 "Linux Foundation" "xHCI Host Controller" ""
usbdev "$SYS_ONE" 1-1 04f9 0054 07 02 "Brother" "HL-1110 series" "E7A123456"
usbdev "$SYS_ONE" 1-2 10c4 ea60 ff 00 "ITead" "Sonoff Zigbee 3.0 USB Dongle Plus" "abc"
cp -R "$SYS_ONE" "$SYS_TWO"
usbdev "$SYS_TWO" 1-3 03f0 1234 07 04 "HP" "OfficeJet 8010" "CN999"
usbdev "$SYS_NONE" usb1 1d6b 0002 09 00 "Linux Foundation" "xHCI Host Controller" ""
SYS_DUAL="$WORK/sys-dual"
usbdev "$SYS_DUAL" 1-1 03f0 5678 07 02 "HP" "LaserJet M110we" "VNB1"
mkdir -p "$SYS_DUAL/1-1/1-1:1.1"; echo 07 >"$SYS_DUAL/1-1/1-1:1.1/bInterfaceClass"; echo 04 >"$SYS_DUAL/1-1/1-1:1.1/bInterfaceProtocol"

SYS_TWINS="$WORK/sys-twins"   # two identical printers; A1 is a prefix of A12
usbdev "$SYS_TWINS" 1-1 04f9 0054 07 02 "Brother" "HL-1110 series" "A12"
usbdev "$SYS_TWINS" 1-2 04f9 0054 07 02 "Brother" "HL-1110 series" "A1"
SYS_EVIL="$WORK/sys-evil"     # descriptor strings that try to break out
usbdev "$SYS_EVIL" 1-1 04f9 0054 07 02 'Bro"|ther' '-rf $(id);`id`' 'X", MODE="0666'

# --- runner -----------------------------------------------------------------
for v in $(compgen -v CUPS_LXC_); do unset "$v"; done   # the caller's settings must not leak in
export FX_PVE="$WORK/pve" FX_CALLS="$WORK/calls" FX_ENVDUMP="$WORK/envdump"
OUT="$WORK/out"
defaults() {
  export FX_PVESM='Name Type Status Total Used Available %\nlocal dir active 1 1 1 1%\nlocal-lvm lvmthin active 1 1 1 1%\n'
  export FX_PVEAM_AVAIL='system          alpine-3.20-default_20240908_amd64.tar.xz\nsystem          debian-12-standard_12.7-1_amd64.tar.zst\nsystem          debian-13-standard_13.1-2_amd64.tar.zst\nsystem          ubuntu-24.04-standard_24.04-2_amd64.tar.zst\n'
  export FX_PVEAM_LIST='NAME SIZE\n'
  unset FX_TAKEN FX_PCT_STATUS FX_VERIFY_RC FX_PROVISION_RC FX_IPS FX_USBDIR_RC
  SYSFS="$SYS_ONE"
  rm -rf "$WORK/udev" "$WORK/pve"; mkdir -p "$WORK/udev" "$WORK/pve" "$WORK/usbdev"
}
runit() {  # runit [args…]   (stdin is not a terminal, so no whiptail)
  : >"$FX_CALLS"; : >"$FX_ENVDUMP"
  export -p | grep '^declare -x FX_' >"$STUBS/fx.env"
  env CUPS_LXC_TEST=1 CUPS_LXC_TEST_SYSFS="$SYSFS" CUPS_LXC_TEST_UDEV="$WORK/udev" \
    CUPS_LXC_TEST_CONF="$WORK/pve" CUPS_LXC_TEST_LOCK="$WORK/lock" CUPS_LXC_TEST_USBDEV="$WORK/usbdev" \
    PATH="$STUBS:$PATH" bash "$ROOT/cups-lxc.sh" "$@" </dev/null >"$OUT" 2>&1
}
t() {  # t <name> <expected-rc|nonzero> <command…>
  local name="$1" want="$2"; shift 2
  "$@"; local rc=$?
  if [[ $want == "$rc" || ($want == nonzero && $rc != 0) ]]; then pass=$((pass + 1)); printf '  ok   %s\n' "$name"
  else fail=$((fail + 1)); printf '  FAIL %s (rc=%s, want %s)\n' "$name" "$rc" "$want"; sed 's/^/       | /' "$OUT"; fi
}
out()    { grep -qF -- "$1" "$OUT"; }
called() { grep -qF -- "$1" "$FX_CALLS"; }
nocall() { ! grep -q . "$FX_CALLS"; }
nofile() { [[ -z "$(find "$WORK/udev" "$WORK/pve" -mindepth 1)" ]]; }
infile() { grep -qF -- "$2" "$1"; }
count()  { [[ "$(grep -cF -- "$2" "$1")" == "$3" ]]; }

echo "dry run"
defaults
t "dry run with one printer succeeds"             0 runit --dry-run
t "  … picks the Debian 12 template"              0 out 'pct create 110 local:vztmpl/debian-12-standard_12.7-1_amd64.tar.zst'
t "  … on local-lvm, unprivileged, nesting"       0 out '--rootfs local-lvm:4 --net0 name=eth0,bridge=vmbr0,ip=dhcp,ip6=auto --ostype debian --unprivileged 1 --features nesting=1'
t "  … detects the Brother, not the Zigbee stick" 0 out 'printer 04f9:0054: Brother HL-1110 series (serial E7A123456)'
t "  … chooses brlaser"                           0 out 'driver brlaser'
t "  … names the queue after the model"           0 out 'queue "HL-1110"'
t "  … udev rule gives the node to CT root + lp"  0 out 'ATTR{idVendor}=="04f9", ATTR{idProduct}=="0054", ATTR{serial}=="E7A123456", OWNER="100000", GROUP="100007", MODE="0660"'
t "  … binds /dev/bus/usb"                        0 out 'lxc.mount.entry: /dev/bus/usb dev/bus/usb none bind,optional,create=dir'
t "  … passes the serial into the container"      0 out 'P_SERIAL=E7A123456'
t "  … makes no calls"                            0 nocall
t "  … writes no files"                           0 nofile
t "  … and lists what happens inside the container" 0 out 'apt-get install --no-install-recommends cups cups-client cups-filters avahi-daemon avahi-utils ca-certificates curl usbutils printer-driver-brlaser unattended-upgrades'
PRINTER=SomeQueue IP=garbage t "stray PRINTER/IP in the environment are ignored" 0 runit --dry-run
CUPS_LXC_HOSTNAME=office runit --dry-run
t "CUPS_LXC_* variables are honoured"            0 out 'hostname office'
t "static IP and VLAN end up in net0"             0 runit --dry-run --ip 192.168.0.6/24 --gw 192.168.0.1 --vlan 20
t "  … as given"                                  0 out 'ip=192.168.0.6/24,gw=192.168.0.1,ip6=auto,tag=20'

echo "refusals"
defaults
t "real run without a terminal needs --yes"       nonzero runit
t "  … and changes nothing"                       0 nocall
t "unknown argument"                              nonzero runit --dry-rn
t "bad hostname"                                  nonzero runit --dry-run --hostname Print_Server
t "bad printer id"                                nonzero runit --dry-run --printer 4f9:54
t "static IP without a gateway"                   nonzero runit --dry-run --ip 192.168.0.6/24
t "unknown driver"                                nonzero runit --dry-run --driver foo
t "shell in a value"                              nonzero runit --dry-run --queue 'x;touch /tmp/pwned'
t "--existing without --ctid"                     nonzero runit --dry-run --existing
FX_TAKEN="105" t "id already in use"              nonzero runit --dry-run --ctid 105
SYSFS="$SYS_NONE" t "no printer attached"         nonzero runit --dry-run
t "  … says how to check"                         0 out "check 'lsusb'"
SYSFS="$SYS_TWO" t "two printers need --printer"  nonzero runit --dry-run
t "  … and lists them"                            0 out '04f9:0054:E7A123456 03f0:1234:CN999'
t "--printer that isn't attached"                 nonzero runit --dry-run --printer 1234:5678

t "octet above 255"                               nonzero runit --dry-run --ip 192.168.0.300/24 --gw 192.168.0.1
t "queue name that looks like an option"          nonzero runit --dry-run --queue -x
CUPS_LXC_ROOT_UID=0100000 t "uid with a leading zero (octal)" nonzero runit --dry-run
t "  … says why"                                  0 out 'is not a uid'
printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\n' >"$WORK/id"
t "private key as --ssh-key"                      nonzero runit --dry-run --ssh-key "$WORK/id"
t "  … says to pass the .pub"                     0 out 'pass the .pub file'
UDEV_DIR=/nonexistent t "stray UDEV_DIR is ignored" 0 runit --dry-run
t "  … really"                                    nonzero out '/nonexistent'

echo "warnings in the plan"
defaults
runit --dry-run
t "none by default"                               nonzero out 'WARNING'
runit --dry-run --network-access any
t "--network-access any names IPv6"               0 out 'public IPv6'

echo "printer choice"
defaults
SYSFS="$SYS_TWINS" t "identical printers: VID:PID is ambiguous" nonzero runit --dry-run --printer 04f9:0054
t "  … says to add the serial"                    0 out 'VID:PID:SERIAL'
SYSFS="$SYS_TWINS" t "identical printers: with the serial" 0 runit --dry-run --printer 04f9:0054:A1
t "  … only that one is in the rule"              0 out 'ATTR{serial}=="A1", OWNER'
SYSFS="$SYS_EVIL" t "hostile descriptor strings"  0 runit --yes
t "  … nothing of them in the rule"               0 count "$WORK/udev/70-cups-lxc-110.rules" '0666' 0
t "  … a warning instead of a serial match"       0 out 'every USB device with id 04f9:0054'
t "  … queue name starts with a letter"           0 infile "$FX_ENVDUMP" 'P_QUEUE=rf_id_id'
defaults
SYSFS="$SYS_TWO" runit --dry-run --printer 03f0:1234
t "IPP-over-USB-only printer → ipp-usb"           0 out 'driver ipp-usb'
t "  … with a watchdog for replugs"               0 out 'ipp-usb-watchdog.timer'
SYSFS="$SYS_DUAL" runit --dry-run
t "printer with a classic interface too → usb backend" 0 out 'driver hpcups'
SYSFS="$SYS_TWO" runit --dry-run --printer 03f0:1234 --driver hpcups --queue Office
t "--driver and --queue override"                 0 out 'queue "Office", driver hpcups'

echo "real run (stubbed Proxmox)"
defaults
t "creates and provisions the container"          0 runit --yes
t "  … downloads the template"                    0 called 'pveam download local debian-12-standard_12.7-1_amd64.tar.zst'
t "  … creates CT 110"                            0 called 'pct create 110 local:vztmpl/debian-12-standard_12.7-1_amd64.tar.zst'
t "  … writes the udev rule"                      0 infile "$WORK/udev/70-cups-lxc-110.rules" 'OWNER="100000", GROUP="100007", MODE="0660"'
t "  … reloads and triggers udev"                 0 called 'udevadm trigger --subsystem-match=usb'
t "  … adds the cgroup rule to the CT config"     0 infile "$WORK/pve/110.conf" 'lxc.cgroup2.devices.allow: c 189:* rwm'
t "  … starts it"                                 0 called 'pct start 110'
t "  … runs provisioning inside"                  0 called 'exec ct_provision'
t "  … with the right inputs"                     0 infile "$FX_ENVDUMP" 'P_QUEUE=HL-1110'
t "  … and verifies"                              0 called 'exec ct_verify'
t "  … and prints the address"                    0 out 'https://192.168.0.50:631'
FX_PVEAM_LIST='local:vztmpl/debian-12-standard_12.7-1_amd64.tar.zst 120MB\n' \
  t "template already present"                    0 runit --yes
t "  … isn't downloaded again"                    nonzero called 'pveam download'
FX_VERIFY_RC=1 t "failed checks fail the run"     nonzero runit --yes
FX_PROVISION_RC=1 t "failed provisioning fails the run" nonzero runit --yes
t "  … before verifying"                          nonzero called 'exec ct_verify'
t "  … and says to re-run with --existing"        0 out '--existing --ctid 110'

SECRET_TOKEN=hunter2 runit --yes
t "host environment doesn't reach the container"  nonzero called 'LEAKED'
t "escape sequences from the container are dropped" nonzero grep -q $'\033' "$OUT"
t "  … also in their UTF-8 form"                  nonzero grep -q $'\302\233' "$OUT"
t "  … and ✓ survives"                            0 out '✓ done'
FX_IPS='\\033[31mevil' runit --yes
t "a bogus address isn't printed"                 0 out 'https://<container-ip>:631'
defaults
FX_CREATE_RC=1 t "failed pct create stops the run" nonzero runit --yes
t "  … and leaves nothing on the host"            0 nofile
defaults
printf 'arch: amd64\nunprivileged: 1\n' >"$WORK/pve/105.conf"
printf 'OWNER="100000"\n' >"$WORK/udev/70-cups-lxc-105.rules"
runit --yes
runit --dry-run --existing --ctid 105
t "devices handed over earlier are taken back"     0 bash -c "grep -A1 'find .*-uid 100000 -exec chown root:root' '$OUT' | grep -q 'udevadm trigger'"
runit --yes
t "second print container: warns about the shared uid" 0 out 'containers 110 and 105'

echo "--existing"
defaults
printf 'arch: amd64\nhostname: printserver\nunprivileged: 1\nlxc.cgroup2.devices.allow: c 189:* rwm\nlxc.mount.entry: /dev/bus/usb dev/bus/usb none bind,optional,create=dir\n' >"$WORK/pve/110.conf"
FX_PCT_STATUS='status: running' t "configured, running CT"   0 runit --yes --existing --ctid 110
t "  … doesn't create anything"                   nonzero called 'pct create'
t "  … doesn't duplicate config lines"            0 count "$WORK/pve/110.conf" 'lxc.mount.entry' 1
t "  … doesn't reboot it"                         nonzero called 'pct reboot'
printf 'arch: amd64\nunprivileged: 1\n' >"$WORK/pve/110.conf"
FX_PCT_STATUS='status: running' t "running CT without passthrough" 0 runit --yes --existing --ctid 110
t "  … gets the lines"                            0 count "$WORK/pve/110.conf" 'lxc.mount.entry' 1
t "  … and a reboot to apply them"                0 called 'pct reboot 110'
FX_USBDIR_RC=1 FX_PCT_STATUS='status: running' runit --yes --existing --ctid 110
t "lines there but not active → reboot"           0 called 'pct reboot 110'
printf 'arch: amd64\nhostname: Print.Office\nunprivileged: 1' >"$WORK/pve/110.conf"
t "odd hostname, no final newline"                0 runit --yes --existing --ctid 110
t "  … the last key is intact"                    0 grep -qx 'unprivileged: 1' "$WORK/pve/110.conf"
t "  … no temp file left"                         0 bash -c "[[ \$(ls '$WORK/pve') == 110.conf ]]"
printf 'arch: amd64\nlock: backup\nunprivileged: 1\n' >"$WORK/pve/110.conf"
t "locked by a backup: refused"                   nonzero runit --yes --existing --ctid 110
t "  … config untouched"                          0 count "$WORK/pve/110.conf" 'lxc.' 0
printf 'arch: amd64\nunprivileged: 1\n' >"$WORK/pve/110.conf"
( flock 9; sleep 2; printf 'memory: 1024\n' >>"$WORK/pve/110.conf" ) 9>"$WORK/lock/pve-config-110.lock" &
sleep 0.5; runit --yes --existing --ctid 110; wait
t "waits for Proxmox's lock, keeps the other edit" 0 infile "$WORK/pve/110.conf" 'memory: 1024'
t "  … and adds its own"                          0 count "$WORK/pve/110.conf" 'lxc.mount.entry' 1
printf 'arch: amd64\nhostname: office\n' >"$WORK/pve/110.conf"   # PVE omits the key when privileged
: >"$FX_CALLS"
t "privileged CT is refused"                      nonzero runit --yes --existing --ctid 110
t "  … and nothing is changed"                    0 nocall
runit --yes --existing --ctid 110 --allow-privileged
t "--allow-privileged: says what it means"        0 out 'EVERY USB device'
t "privileged CT → host root:lp in the rule"      0 infile "$WORK/udev/70-cups-lxc-110.rules" 'OWNER="0", GROUP="7"'
t "  … summary uses the CT's own hostname"        0 out '@ office"'
printf 'arch: amd64\nunprivileged: 1\n\n[before-cups]\narch: amd64\nlxc.mount.entry: /dev/bus/usb dev/bus/usb none bind,optional,create=dir\nunprivileged: 1\n' >"$WORK/pve/110.conf"
runit --yes --existing --ctid 110
t "CT with a snapshot: still unprivileged"        0 infile "$WORK/udev/70-cups-lxc-110.rules" 'OWNER="100000"'
t "  … lines go into the main section"            0 bash -c "awk '/^\\[/{exit} {print}' '$WORK/pve/110.conf' | grep -qF 'lxc.mount.entry'"
t "  … the snapshot section is untouched"         0 count "$WORK/pve/110.conf" 'lxc.cgroup2' 1
t "missing CT"                                    nonzero runit --yes --existing --ctid 999

echo "in-container functions"
t "ct_provision and ct_verify survive declare -f" 0 bash -c "source '$ROOT/cups-lxc.sh'; bash -n <(declare -f ct_provision ct_verify)"

CT="$WORK/ct-stubs"; mkdir -p "$CT"
cat >"$CT/_stub" <<'STUB'
#!/usr/bin/env bash
name="$(basename "$0")"
log() { printf '%s %s\n' "$name" "$*" >>"$FX_CALLS"; }
case "$name" in
  lpstat) [[ $1 == -r ]] && echo "scheduler is running" ;;
  lpinfo) [[ $1 == -v ]] && printf '%b' "${FX_LPINFO_V:-}"; [[ $1 == -m ]] && printf '%b' "${FX_LPINFO_M:-}"; true ;;
  *)      log "$@" ;;   # apt-get, systemctl, cupsctl, lpadmin
esac
STUB
chmod +x "$CT/_stub"
for c in apt-get systemctl cupsctl lpstat lpinfo lpadmin cupsd; do ln -s _stub "$CT/$c"; done
# Ship the function exactly as ct_run does: its definition only, none of the host's globals.
CT_FN="$(bash -c "source '$ROOT/cups-lxc.sh'; declare -f ct_provision")"
ETC="$WORK/ct-etc"
# What cupsctl leaves after going to --remote-any and back: /admin without any access
# rule, and CUPS on localhost only.
cat >"$WORK/cupsd.conf" <<'CONF'
Listen localhost:631
Listen /run/cups/cups.sock
Browsing Off
<Location />
  Order allow,deny
</Location>
<Location /admin>
  AuthType Default
  Require user @SYSTEM
</Location>
<Location /admin/log>
  AuthType Default
  Order allow,deny
  Allow all
</Location>
<Location /admin/conf>
  Order allow,deny
</Location>
<Policy default>
  <Limit All>
    Order deny,allow
  </Limit>
</Policy>
CONF
loc() { awk -v l="<Location $1>" '$0==l{f=1} f{print} /<\/Location>/{f=0}' "$ETC/cups/cupsd.conf"; }
has() { loc "$1" | grep -q -- "$2"; }
prov() {  # prov [VAR=value…]: run ct_provision with CUPS stubbed
  : >"$FX_CALLS"
  mkdir -p "$ETC/cups" "$ETC/apt/apt.conf.d" "$ETC/avahi"; cp "$WORK/cupsd.conf" "$ETC/cups/cupsd.conf"
  [[ -n ${KEEP_APT:-} ]] || rm -f "$ETC/apt/apt.conf.d/"*
  printf 'VERSION_ID="%s"\n' "${DEB:-12}" >"$ETC/os-release"
  printf '#enable-wide-area=yes\nrlimit-nproc=3\n' >"$ETC/avahi/avahi-daemon.conf"
  env P_ETC="$ETC" P_ENCRYPTION=optional P_AUTO_UPDATES=yes P_QUEUE=HL-1110 P_DRIVER=brlaser P_MODEL=auto P_PAPER=A4 P_SERIAL=E7A123456 \
      P_NETWORK_ACCESS=local P_REMOTE_ADMIN=no P_TRIES=1 "$@" PATH="$CT:$PATH" \
      bash -c "$CT_FN; ct_provision" >"$OUT" 2>&1
}
export FX_LPINFO_M='gutenprint.5.3://brother-hl-1110/expert Brother HL-1110 - CUPS+Gutenprint v5.3.4\ndrv:///brlaser.drv/br1110.ppd Brother HL-1110 series, using brlaser v6\n'
FX_LPINFO_V='direct usb://Brother/HL-1110%20series?serial=OTHER1\ndirect usb://Brother/HL-1110%20series?serial=E7A123456\nnetwork socket\n' \
  t "provision: creates the queue"                0 prov
t "  … on the printer with our serial"            0 called 'lpadmin -p HL-1110 -E -v usb://Brother/HL-1110%20series?serial=E7A123456'
t "  … with the brlaser PPD, not gutenprint"      0 called '-m drv:///brlaser.drv/br1110.ppd -o printer-is-shared=true -o media=A4'
t "  … one cupsctl call with secure defaults"     0 called 'cupsctl --share-printers WebInterface=Yes PreserveJobHistory=3600 PreserveJobFiles=No --no-remote-any --no-remote-admin'
t "  … installs the driver"                       0 called 'printer-driver-brlaser'
t "  … masks cups-browsed before installing"      0 bash -c "grep -m1 -E 'mask|install' '$FX_CALLS' | grep -q 'mask --now cups-browsed'"
t "  … without Recommends"                        0 called 'install --no-install-recommends'
t "  … upgrades packages"                         0 called 'upgrade'
t "  … turns on security updates"                 0 infile "$ETC/apt/apt.conf.d/20auto-upgrades" 'Unattended-Upgrade "1"'
t "  … Avahi wide-area off"                       0 grep -qx 'enable-wide-area=no' "$ETC/avahi/avahi-daemon.conf"
t "  … repairs the missing rule on /admin"        0 has /admin 'Order allow,deny'
t "  … listens on the LAN again"                 0 bash -c "grep -qx 'Port 631' '$ETC/cups/cupsd.conf' && ! grep -qE 'Listen localhost|Browsing Off' '$ETC/cups/cupsd.conf'"
t "  … keeps the local socket"                    0 infile "$ETC/cups/cupsd.conf" 'Listen /run/cups/cups.sock'
t "  … opens / to the local network"              0 has / 'Allow @LOCAL'
t "  … removes Allow all from /admin/log"         nonzero has /admin/log 'Allow'
t "  … leaves / and the policy alone"             0 bash -c "[[ \$(grep -c 'Allow @LOCAL' '$ETC/cups/cupsd.conf') == 1 && \$(grep -c 'Order deny,allow' '$ETC/cups/cupsd.conf') == 1 ]]"
t "  … doesn't force TLS"                         nonzero infile "$ETC/cups/cupsd.conf" 'Encryption'
FX_LPINFO_V='direct usb://Brother/HL-1110%20series?serial=A12\ndirect usb://Brother/HL-1110%20series?serial=A1&interface=1\n' \
  t "provision: serial A1 isn't A12"              0 prov P_SERIAL=A1
t "  … picks A1"                                  0 called 'serial=A1&interface=1'
FX_LPINFO_V='direct usb://Brother/HL-1110%20series?serial=E7A123456\n' prov P_ENCRYPTION=required P_AUTO_UPDATES=no
t "provision: --encryption required, for /"       0 has / 'Encryption Required'
t "  … and /admin"                                0 has /admin 'Encryption Required'
t "provision: --auto-updates no upgrades nothing" nonzero called ' upgrade'
t "  … and configures nothing"                    0 bash -c "[[ -z \$(ls '$ETC/apt/apt.conf.d') ]]"
t "  … no Debian 13 note on 12"                   nonzero out 'NOTE: this container runs Debian 13'
FX_LPINFO_V='direct usb://Brother/HL-1110%20series?serial=E7A123456\n' prov
FX_LPINFO_V='direct usb://Brother/HL-1110%20series?serial=E7A123456\n' DEB=13 KEEP_APT=1 prov P_AUTO_UPDATES=no
t "provision: --auto-updates no turns them off again" 0 infile "$ETC/apt/apt.conf.d/20auto-upgrades" 'Unattended-Upgrade "0"'
t "  … Debian 13 gets a note"                     0 out 'NOTE: this container runs Debian 13'
FX_LPINFO_V='direct usb://Brother/HL-1110%20series\n' \
  t "provision: no serial, one printer → use it"  0 prov P_SERIAL=
FX_LPINFO_V='network socket\n' t "provision: printer not visible" nonzero prov
t "  … explains what to check"                    0 out "CUPS can't see the printer"
FX_LPINFO_V='direct usb://Canon/LBP9999?serial=E7A123456\n' t "provision: no matching driver" nonzero prov
t "  … says how to pick one"                      0 out 'no installed driver matches'
t "  … and creates no queue"                      nonzero called 'lpadmin'
FX_LPINFO_V='direct usb://Brother/HL-1110%20series?serial=E7A123456\n' \
  t "provision: --model overrides the match"      0 prov P_MODEL=everywhere
t "  … as given"                                  0 called '-m everywhere'
FX_LPINFO_V='direct usb://Brother/HL-1110%20series?serial=E7A123456\n' prov P_NETWORK_ACCESS=any P_REMOTE_ADMIN=yes
t "provision: opt-in network access and admin"    0 called '--remote-any --remote-admin'
t "  … admin still only from the local network"   0 bash -c "[[ \$(grep -c 'Allow @LOCAL' '$ETC/cups/cupsd.conf') == 3 ]]"
t "  … / is open to everyone, as asked"          0 has / 'Allow all'
t "  … /admin asks for a login, also where Debian 12 has none" 0 bash -c "[[ \$(grep -c 'AuthType Default' '$ETC/cups/cupsd.conf') == 3 ]]"
t "  … never Allow all on /admin"                 nonzero has /admin/log 'Allow all'

# avahi-browse prints the record and then never returns, as seen on Debian 12.
VS="$WORK/verify-stubs"; mkdir -p "$VS"
printf '#!/bin/sh\necho "192.0.2.5 "\n' >"$VS/hostname"
cat >"$VS/avahi-browse" <<'STUB'
#!/bin/sh
echo '=;eth0;IPv4;HL-1110;_ipp._tcp;local;ct.local;192.0.2.5;631;"rp=printers/HL-1110" "URF=V1.4"'
exec sleep 60
STUB
chmod +x "$VS"/*
VERIFY_FN="$(bash -c "source '$ROOT/cups-lxc.sh'; declare -f ct_verify")"
env P_QUEUE=HL-1110 P_DRIVER=brlaser P_NETWORK_ACCESS=local P_REMOTE_ADMIN=no P_ENCRYPTION=optional \
  P_AUTO_UPDATES=no PATH="$VS:$CT:$PATH" bash -c "$VERIFY_FN; ct_verify" >"$OUT" 2>&1
t "verify: finds the Bonjour record though avahi-browse hangs" 0 out '✓ advertised over Bonjour'
t "  … and the AirPrint one"                      0 out '✓ AirPrint TXT record'

echo "ways to start it"
t "bash -c with the script's text (one-line install)" 0 bash -c 'bash -c "$(cat "$1")" cups-lxc --version | grep -qx "[0-9.]*"' _ "$ROOT/cups-lxc.sh"
t "bash < script"                                 0 bash -c 'bash -s -- --version <"$1" | grep -qx "[0-9.]*"' _ "$ROOT/cups-lxc.sh"
t "sourcing doesn't run it"                       0 bash -c 'source "$1"; [[ -n $VERSION ]]' _ "$ROOT/cups-lxc.sh"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
