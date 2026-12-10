# shellcheck shell=bash
# shellcheck disable=SC2034  # globals defined here are consumed by the other lib files
# Shared helpers: exit codes, option globals, colours, messages. Sourced, never run.
# No `set` options here: the entry script owns them.

[[ -n ${_VM2LXC_COMMON:-} ]] && return 0
_VM2LXC_COMMON=1

VM2LXC_VERSION="0.2.0-alpha"

# Exit codes. 0/10/20 are preflight verdicts; the rest are errors (sysexits-flavoured).
EXIT_OK=0
EXIT_YELLOW=10
EXIT_RED=20
EXIT_USAGE=64
EXIT_DATAERR=65 # the VM's disks cannot be planned (unsupported storage, unreadable path)
EXIT_NOINPUT=66
EXIT_ENV=69
EXIT_NOTIMPL=70
EXIT_REFUSED=77 # a safety rail refused an action (see docs/snapshot-layer.html)

# Global options, filled by parse_args in the entry script.
OPT_YES=0
OPT_DRY_RUN=0
OPT_NO_TUI=0
OPT_NO_INSPECT=0
OPT_ANSWERS=""
OPT_NODE=""
OPT_HELP=0
OPT_VERSION=0
OPT_CTID=""        # convert: the container id (default: the next free one)
OPT_MEMORY=""
OPT_CORES=""
OPT_HOSTNAME=""
OPT_SIZE=""        # convert: RRD sizing preset (keep|recommended|lean; D8)
OPT_PRIVILEGED=0  # convert: opt in to a privileged container (D5)
OPT_START=0       # convert: start the container when done (the cutover)
OPT_JSON=0        # preflight/scan/status/verify: emit machine-readable JSON
OPT_SOAK_DAYS=7   # status: soak window in days before noting VM is ready to retire (D10)
OPT_SOAK_SET=0
POSITIONAL=()

# sanitize_text <text>: neutralise everything a terminal would act on; the result is in REPLY (no
# subshell, so it is cheap enough to run on every config value). The ASCII control class alone is
# locale-dependent: in the C locale a UTF-8 C1 control (U+009B, the 8-bit CSI = C2 9B) passes through,
# and so do bidi overrides (U+202E) that can make a name read backwards.
sanitize_text() {
  local LC_ALL=C v=$1
  v=${v//[[:cntrl:]]/?}
  v=${v//$'\xc2'[$'\x80'-$'\x9f']/??}                  # C1 controls
  v=${v//$'\xe2\x80'[$'\x8e\x8f\xaa'-$'\xae']/???}     # LRM, RLM and the bidi embeddings/overrides
  v=${v//$'\xe2\x81'[$'\xa6'-$'\xa9']/???}             # the bidi isolates
  REPLY=$v
}

color_init() {
  if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
    C_RED=$'\033[1;31m'
    C_YEL=$'\033[1;33m'
    C_GRN=$'\033[1;32m'
    C_DIM=$'\033[2m'
    C_BLD=$'\033[1m'
    C_RST=$'\033[0m'
  else
    C_RED='' C_YEL='' C_GRN='' C_DIM='' C_BLD='' C_RST=''
  fi
}
color_init

die() {
  local code=$1
  shift
  printf 'vm2lxc: error: %s\n' "$*" >&2
  exit "$code"
}

warn() {
  printf 'vm2lxc: warning: %s\n' "$*" >&2
}

# A VMID is a plain integer, 100 or higher (Proxmox's own lower bound, no leading zeros).
vmid_valid() {
  [[ $1 =~ ^[1-9][0-9]{2,8}$ ]]
}

# progress_emit <stage> <i> <n> <step-kind>: tell the menu's progress bar which step is about to run, as one
# tab-separated line appended to $VM2LXC_PROGRESS_FILE. A no-op unless the menu set it, and only for a plain
# file that already exists (never a symlink: this runs as root). A failed write never fails the run.
progress_emit() {
  local f=${VM2LXC_PROGRESS_FILE:-}
  [[ -n $f && -f $f && ! -L $f ]] || return 0
  printf 'P\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >>"$f" 2>/dev/null || true
}

usage() {
  cat <<EOF
vm2lxc ${VM2LXC_VERSION}: convert a Proxmox QEMU VM into an LXC container, safely (ALPHA)

Usage: vm2lxc [options] [<command> [args]]

With no command, at a terminal, vm2lxc opens the menu.

Commands:
  menu               the interactive menu (whiptail, or plain prompts): pick a VM, review the
                     plan and the settings on one screen, then Continue. It only runs this same
                     program with the flags it shows you, and changes nothing until you Continue
  preflight <vmid>   convertibility check: verdict, reasons, sizing. Unless --no-inspect, it also looks
                     inside the VM's disk (read-only snapshot, torn down again) for the 12 guest checks
  scan [vmid...]     rank the VMs on this node (or just the ones named) by verdict and RAM saved;
                     like preflight it looks inside each disk that the VM config did not already rule out
  inspect <vmid>     show the plan to mount the VM's disks read-only from storage
                     snapshots; with --yes, do it, look inside, and tear it all down
  cleanup            tear down anything a crashed inspect left behind (lists first,
                     removes with --yes). Only touches objects in vm2lxc's own journals
  convert <vmid>     show the plan to turn the VM into a NEW container; with --yes, do it:
                     stop the VM (stop-and-copy), snapshot, copy, create the container (stopped
                     unless --start). The VM and its disks are kept, never deleted
  verify <ct>        read-only post-conversion audit (D12): check ownership tag, dual-run safety,
                     VM autostart, MAC/mount parity, and (when running) init, network, mounts, TUN
  status             read-only dashboard of committed conversions, soak progress (D10), unfinished
                     runs needing cleanup, and run-lock state
  undo <ct>          reverse a conversion: destroy the container and start the VM again
                     (shows what it will do; --yes to do it)

Options:
  --yes              really execute (inspect, convert, undo, cleanup); without it they only show a plan
  --ctid N           convert: the container id to create (default: the next free id)
  --start            convert: start the container when done (the cutover)
  --privileged       convert: create a privileged container (default: unprivileged)
  --memory MB        convert: container RAM (default: the VM's, or from --size)
  --cores N          convert: container cores (default: the VM's, or from --size)
  --size MODE        convert: RRD sizing preset: keep (default), recommended, or lean (D8; under 24h keeps VM size)
  --hostname NAME    convert: container hostname (default: the VM's name)
  --json             preflight, scan, status, verify: emit machine-readable JSON on stdout
  --soak-days N      status: soak window in days (default: 7; D10)
  --answers FILE     menu only: take every answer from FILE (key=value lines: action, vm, ct, ctid,
                     hostname, memory, cores, size, privileged, start, continue) and ask nothing. It
                     executes only with continue=yes in the file AND --yes on the command line
  --no-inspect       preflight and scan: do NOT look inside the disks, config checks only (nothing is
                     snapshotted or mounted). --dry-run does the same
  --dry-run          show what would happen; for preflight and scan it means --no-inspect
  --no-tui           menu only: plain prompts, no whiptail
  --node NAME        PVE node name (default: this host's short hostname)
  -h, --help         this text
  --version          print the version

Exit codes: 0 green/pass, 10 yellow/warn, 20 red/fail (preflight and verify); 64 bad usage;
65 the VM's disks cannot be planned; 66 VM not found; 69 environment problem (not root, not PVE, missing tool);
77 a safety rail refused an action (or a RED verdict stopped convert).

Run as root on a Proxmox VE 8.x/9.x node. preflight and scan read the VM config and, unless
--no-inspect or --dry-run, look inside each disk through a read-only snapshot of it that they tear
down again. inspect, convert, undo and cleanup change things only with --yes. Everything any of them
creates is recorded in a journal first: snapshots named vm2lxc-..., and the one container convert
creates (tagged vm2lxc-<run>). A VM's disks are never written.
EOF
}
