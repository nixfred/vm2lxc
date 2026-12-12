#!/usr/bin/env bash
# A STATEFUL fake of the storage tools the snapshot layer drives: zfs, lvs, lvcreate,
# lvchange, lvremove, losetup, lsblk, mount, umount, mountpoint, udevadm, and for convert/undo
# qm, pct, blkid and lxc-usernsexec. (tar, sed, cp, touch and ln are the REAL tools: they run against
# the fake guest and the fake container root, so the fix-ups and the staged archive are really exercised.)
# Installed as symlinks with those names (see tests/hostexec.bats). It remembers what
# exists under $FAKE_STATE, so a test can assert "the source is untouched", "nothing of
# ours is left" and "things were destroyed in the right order" (calls.log keeps the order).
#
#   FAKE_STATE   state directory (required)
#   FAKE_FAIL    comma list of key:N[:rc], fail the Nth call of key with exit code rc (default 1).
#                key = tool, or zfs.<verb>, or losetup.attach / .detach / .list.
#   FAKE_ZD_MAP  comma list clone=/dev/zdN: lsblk then reports the KERNEL name of that zvol, as the
#                real tool does, instead of the /dev/zvol/<clone> path it was given.
#   VM2LXC_CT_ROOT  where the fake container roots live (the tool's own test seam; required by pct)
#   $FAKE_STATE/guest/<enc device>  a directory copied into the mount point when that device is mounted
#   $FAKE_STATE/vm/<id>.state       running|stopped (default running); .onboot is written by `qm set`
#   $FAKE_STATE/blkid/<enc device>.UUID|.LABEL  what blkid prints for a device
#   FAKE_SLEEP_LSBLK  seconds to sleep inside lsblk (so a test can signal a running inspect)
#   FAKE_SLEEP_DESTROY seconds to sleep inside `zfs destroy` (a window to signal a running teardown)
#   FAKE_SLEEP_PCT     seconds to sleep inside every `pct` call (makes undo slow enough for a progress bar to show steps)
#
# It is stricter than the real tools where that helps catch bugs: `zfs destroy` and `umount`
# reject any flag, `lvremove` insists on exactly `-y <lv>`, `losetup -d` and `lvremove` fail
# while the device is still in use.

name=${0##*/}
S=${FAKE_STATE:?FAKE_STATE not set}
mkdir -p "$S/zfs" "$S/lvm" "$S/loops" "$S/lsblk" "$S/count" "$S/vm" "$S/ct" "$S/blkid"

# remove a directory tree of the fake (modes made writable first)
wipe() {
  [[ -d $1 ]] || return 0
  chmod -R u+rwX "$1" 2>/dev/null || true
  find "$1" -depth -delete
}
printf '%s %s\n' "$name" "$*" >>"$S/calls.log"

# A child must never inherit the run lock (the executor closes it before every exec).
for _fd in /proc/"$$"/fd/*; do
  case $(readlink "$_fd" 2>/dev/null) in
    */lock) printf 'LEAK %s holds %s\n' "$name" "$(readlink "$_fd")" >>"$S/leaks.log" ;;
  esac
done

enc() {
  local x=${1//\//%2F}
  printf '%s' "${x//@/%40}"
}

maybe_fail() { # key
  local key=$1 n spec
  n=$(($(cat "$S/count/$key" 2>/dev/null || echo 0) + 1))
  printf '%s' "$n" >"$S/count/$key"
  IFS=, read -ra specs <<<"${FAKE_FAIL:-}"
  for spec in "${specs[@]}"; do
    IFS=: read -r k c rc <<<"$spec" # key:N[:exit-code], exit code defaults to 1
    if [[ $k == "$key" && $c == "$n" ]]; then
      echo "fake $name: injected failure ($spec)" >&2
      exit "${rc:-1}"
    fi
  done
}

zrec() { printf '%s/zfs/%s' "$S" "$(enc "$1")"; }
lrec() { printf '%s/lvm/%s__%s' "$S" "${1%%/*}" "${1#*/}"; }
getp() { # file prop
  sed -n "s/^$2=//p" "$1" | head -1
}

# device -> exists? (rc 0/1) and, for loop devices, the template file to list
dev_exists() {
  local d=$1 base
  case $d in
    /dev/zvol/*)
      base=${d#/dev/zvol/}
      base=${base%-part[0-9]*}
      [[ -f $(zrec "$base") ]]
      ;;
    /dev/loop*)
      base=${d%%p[0-9]*}
      [[ $d =~ ^/dev/loop[0-9]+ ]] && [[ -f $S/loops/${BASH_REMATCH[0]#/dev/loop} ]]
      ;;
    /dev/zd*)
      [[ $d =~ ^(/dev/zd[0-9]+) ]] || return 1
      base=${BASH_REMATCH[1]}
      local ent
      IFS=, read -ra ents <<<"${FAKE_ZD_MAP:-}"
      for ent in "${ents[@]}"; do
        [[ ${ent#*=} == "$base" && -f $(zrec "${ent%%=*}") ]] && return 0
      done
      return 1
      ;;
    *) return 1 ;;
  esac
}

case $name in
  zfs)
    verb=${1:-}
    maybe_fail "zfs.$verb"
    case $verb in
      snapshot)
        shift
        props=()
        while [[ ${1:-} == -o ]]; do
          props+=("$2")
          shift 2
        done
        for n in "$@"; do
          [[ -f $(zrec "${n%@*}") ]] || {
            echo "cannot open '${n%@*}': dataset does not exist" >&2
            exit 1
          }
          [[ ! -f $(zrec "$n") ]] || {
            echo "cannot create snapshot '$n': dataset already exists" >&2
            exit 1
          }
        done
        for n in "$@"; do
          { echo "kind=snap"; printf '%s\n' "${props[@]}"; } >"$(zrec "$n")"
        done
        ;;
      clone)
        shift
        props=()
        while [[ ${1:-} == -o ]]; do
          props+=("$2")
          shift 2
        done
        snap=$1 clone=$2
        [[ -f $(zrec "$snap") ]] || {
          echo "cannot open '$snap': dataset does not exist" >&2
          exit 1
        }
        [[ ! -f $(zrec "$clone") ]] || {
          echo "cannot create '$clone': dataset already exists" >&2
          exit 1
        }
        { echo "kind=clone"; echo "origin=$snap"; printf '%s\n' "${props[@]}"; } >"$(zrec "$clone")"
        echo "$clone" >>"$(zrec "$snap").clones"
        ;;
      list) # list -H -o name -t <snapshot|volume> <name>
        [[ $# -eq 7 && $5 == -t ]] || {
          echo "fake zfs: unsupported list arguments: $*" >&2
          exit 2
        }
        [[ -f $(zrec "$7") ]] || {
          echo "cannot open '$7': dataset does not exist" >&2
          exit 1
        }
        echo "$7"
        ;;
      get) # get -H -o value [-s local] <prop> <name>
        if [[ $5 == -s ]]; then
          [[ $6 == local ]] || exit 2
          prop=$7 target=$8
          src_local=1
        else
          prop=$5 target=$6
          src_local=0
        fi
        f=$(zrec "$target")
        [[ -f $f ]] || {
          echo "cannot open '$target': dataset does not exist" >&2
          exit 1
        }
        v=$(getp "$f" "$prop")
        # a property INHERITED from a parent is not local: the fake models it as "inherited:<prop>=..."
        if ((src_local)) && [[ -z $v ]]; then
          exit 0
        fi
        echo "${v:--}"
        ;;
      destroy)
        shift
        [[ $# -eq 1 && $1 != -* ]] || {
          echo "fake zfs: unsupported flags or arguments to destroy: $*" >&2
          exit 2
        }
        [[ -z ${FAKE_SLEEP_DESTROY:-} ]] || sleep "$FAKE_SLEEP_DESTROY"
        f=$(zrec "$1")
        [[ -f $f ]] || {
          echo "cannot open '$1': dataset does not exist" >&2
          exit 1
        }
        if [[ -s $f.clones ]]; then
          while read -r c; do
            [[ -f $(zrec "$c") ]] && {
              echo "cannot destroy '$1': snapshot has dependent clones" >&2
              exit 1
            }
          done <"$f.clones"
        fi
        origin=$(getp "$f" origin)
        rm -f "$f" "$f.clones"
        [[ -n $origin && -f $(zrec "$origin").clones ]] && sed -i "\#^$1\$#d" "$(zrec "$origin").clones"
        echo "DESTROYED $1" >>"$S/events.log"
        ;;
      *)
        echo "fake zfs: unsupported verb '$verb'" >&2
        exit 2
        ;;
    esac
    ;;

  lvs)
    maybe_fail lvs
    vg=${6:?}
    ls "$S/lvm/${vg}__"* >/dev/null 2>&1 || {
      echo "  Volume group \"$vg\" not found" >&2
      exit 5
    }
    for f in "$S/lvm/${vg}__"*; do
      lv=${f##*"${vg}__"}
      printf '  %s|%s|%s|%s\n' "$lv" "$(getp "$f" tags)" "$(getp "$f" origin)" "$(getp "$f" attr)"
    done
    ;;
  lvcreate)
    maybe_fail lvcreate
    # lvcreate -s -n <snap> --addtag <tag> <vg>/<origin>
    snap=$3 tag=$5 origin=$6 vg=${6%%/*}
    [[ -f $(lrec "$origin") ]] || {
      echo "  Failed to find logical volume \"$origin\"" >&2
      exit 5
    }
    [[ ! -f $(lrec "$vg/$snap") ]] || {
      echo "  Logical Volume \"$snap\" already exists in volume group \"$vg\"" >&2
      exit 5
    }
    printf 'tags=%s\norigin=%s\nattr=Vwi---tz-k\nactive=0\n' "$tag" "${origin#*/}" >"$(lrec "$vg/$snap")"
    ;;
  lvchange)
    maybe_fail lvchange
    if [[ $1 == -pr ]]; then
      f=$(lrec "$2")
      [[ -f $f ]] || exit 5
      sed -i 's/^attr=Vw/attr=Vr/' "$f"
    elif [[ $1 == -ay && $2 == -K ]]; then
      f=$(lrec "$3")
      [[ -f $f ]] || exit 5
      sed -i 's/^active=.*/active=1/' "$f"
    else
      echo "fake lvchange: unsupported arguments: $*" >&2
      exit 2
    fi
    ;;
  lvremove)
    maybe_fail lvremove
    [[ $# -eq 2 && $1 == -y ]] || {
      echo "fake lvremove: unsupported arguments (only '-y <lv>'): $*" >&2
      exit 2
    }
    f=$(lrec "$2")
    [[ -f $f ]] || {
      echo "  Failed to find logical volume \"$2\"" >&2
      exit 5
    }
    for l in "$S"/loops/*; do
      [[ -f $l ]] || continue
      [[ $(cat "$l") == "/dev/$2" ]] && {
        echo "  Logical volume $2 in use." >&2
        exit 5
      }
    done
    rm -f "$f"
    echo "LVREMOVED $2" >>"$S/events.log"
    ;;

  losetup)
    case $1 in
      -r)
        maybe_fail losetup.attach
        dev=$5 lv=${dev#/dev/}
        [[ -f $(lrec "$lv") && $(getp "$(lrec "$lv")" active) == 1 ]] || {
          echo "losetup: $dev: failed to set up loop device: No such file or directory" >&2
          exit 1
        }
        n=0
        while [[ -e $S/loops/$n ]]; do n=$((n + 1)); done
        printf '%s' "$dev" >"$S/loops/$n"
        echo "/dev/loop$n"
        ;;
      -j)
        maybe_fail losetup.list
        for l in "$S"/loops/*; do
          [[ -f $l ]] || continue
          [[ $(cat "$l") == "$2" ]] && echo "/dev/loop${l##*/}: [0000]:0 (/dev/dm-0)"
        done
        true
        ;;
      -d)
        maybe_fail losetup.detach
        n=${2#/dev/loop}
        [[ -f $S/loops/$n ]] || {
          echo "losetup: $2: detach failed: No such device" >&2
          exit 1
        }
        grep -q "^$2" "$S/mounts" 2>/dev/null && {
          echo "fake losetup: $2 is still mounted" >&2
          exit 1
        }
        rm -f "$S/loops/$n"
        ;;
      *)
        echo "fake losetup: unsupported arguments: $*" >&2
        exit 2
        ;;
    esac
    ;;

  lsblk)
    maybe_fail lsblk
    [[ -z ${FAKE_SLEEP_LSBLK:-} ]] || sleep "$FAKE_SLEEP_LSBLK"
    [[ $# -eq 6 && $1 == -P && $2 == -n && $3 == -p && $4 == -o && $5 == NAME,FSTYPE,TYPE ]] || {
      echo "fake lsblk: unsupported arguments: $*" >&2
      exit 2
    }
    dev=$6
    dev_exists "$dev" || {
      echo "lsblk: $dev: not a block device" >&2
      exit 32
    }
    # a template line is: NAME [FSTYPE|-] [TYPE]; type is inferred when it is missing
    if [[ $dev == /dev/loop* ]]; then
      n=${dev#/dev/loop}
      tpl="$S/lsblk/$(enc "$(cat "$S/loops/$n")")"
      if [[ -f $tpl ]]; then body=$(sed "s#@LOOP@#$dev#g" "$tpl"); else body=$dev; fi
      root=$dev
    else
      tpl="$S/lsblk/$(enc "$dev")"
      if [[ -f $tpl ]]; then body=$(cat "$tpl"); else body=$dev; fi
      root=$dev
    fi
    clone="" kern=""
    if [[ $dev == /dev/zvol/* && -n ${FAKE_ZD_MAP:-} ]]; then
      IFS=, read -ra ents <<<"$FAKE_ZD_MAP"
      for ent in "${ents[@]}"; do
        [[ /dev/zvol/${ent%%=*} == "$dev" ]] && clone=/dev/zvol/${ent%%=*} kern=${ent#*=}
      done
    fi
    while IFS= read -r line; do
      [[ -n $line ]] || continue
      read -r nm fs ty <<<"$line"
      [[ ${fs:--} == - ]] && fs=""
      if [[ -z ${ty:-} ]]; then
        if [[ $nm == "$root" ]]; then
          [[ $root == /dev/loop* ]] && ty=loop || ty=disk
        elif [[ $nm =~ (p[0-9]+|-part[0-9]+)$ ]]; then ty=part
        else ty=lvm; fi
      fi
      if [[ -n $kern ]]; then # the real lsblk prints KERNEL names for zvols: /dev/zd16, /dev/zd16p1
        nm=${nm/#"$clone"-part/${kern}p}
        nm=${nm/#"$clone"/$kern}
      fi
      printf 'NAME="%s" FSTYPE="%s" TYPE="%s"\n' "$nm" "$fs" "$ty"
    done <<<"$body"
    ;;

  mount)
    maybe_fail mount
    # mount -o <opts> -t <fs> <dev> <mnt>
    opts=$2 fs=$4 dev=$5 mnt=$6
    dev_exists "$dev" || {
      echo "mount: $dev: special device does not exist" >&2
      exit 32
    }
    [[ -d $mnt ]] || {
      echo "mount: $mnt: mount point does not exist" >&2
      exit 32
    }
    [[ ",$opts," == *,ro,* ]] || {
      echo "fake mount: refusing a non-read-only mount ($opts)" >&2
      exit 1
    }
    grep -q "|$mnt|" "$S/mounts" 2>/dev/null && {
      echo "mount: $mnt: already mounted" >&2
      exit 32
    }
    printf '%s|%s|%s|%s\n' "$dev" "$mnt" "$fs" "$opts" >>"$S/mounts"
    if [[ -f $S/rootfs-suffixes ]]; then
      while read -r suf; do
        [[ -n $suf && $dev == *"$suf" ]] && mkdir -p "$mnt/etc" "$mnt/usr" && : >"$mnt/etc/os-release"
      done <"$S/rootfs-suffixes"
    fi
    tpl="$S/guest/$(enc "$dev")"
    if [[ -d $tpl ]]; then cp -a "$tpl/." "$mnt/"; fi
    true
    ;;
  umount)
    maybe_fail umount
    [[ $# -eq 1 && $1 != -* ]] || {
      echo "fake umount: unsupported flags or arguments: $*" >&2
      exit 2
    }
    grep -q "|$1|" "$S/mounts" 2>/dev/null || {
      echo "umount: $1: not mounted." >&2
      exit 32
    }
    grep -v "|$1|" "$S/mounts" >"$S/mounts.new" || true
    mv "$S/mounts.new" "$S/mounts"
    find "${1:?}" -mindepth 1 -depth -delete 2>/dev/null || { chmod -R u+rwX "$1"; find "${1:?}" -mindepth 1 -depth -delete; }
    echo "UMOUNTED $1" >>"$S/events.log"
    ;;
  mountpoint)
    maybe_fail mountpoint
    [[ $1 == -q ]] || exit 2
    [[ -e $2 ]] || {
      echo "mountpoint: $2: No such file or directory" >&2
      exit 32
    }
    # util-linux: 0 = a mountpoint, 1 = exists but is not one (never 2)
    if [[ -f $S/mounts ]] && grep -q "|$2|" "$S/mounts"; then exit 0; fi
    exit 1
    ;;
  udevadm) exit 0 ;;
  qm)
    sub=$1 id=$2
    case $sub in
      status)
        maybe_fail qm.status
        echo "status: $(cat "$S/vm/$id.state" 2>/dev/null || echo running)"
        ;;
      shutdown)
        maybe_fail qm.shutdown
        [[ $3 == --timeout && $4 =~ ^[0-9]+$ ]] || exit 2
        echo stopped >"$S/vm/$id.state"
        echo "VMSTOPPED $id" >>"$S/events.log"
        ;;
      start)
        maybe_fail qm.start
        echo running >"$S/vm/$id.state"
        echo "VMSTARTED $id" >>"$S/events.log"
        ;;
      set)
        maybe_fail qm.set
        if [[ $3 == --onboot && $4 =~ ^[01]$ ]]; then
          echo "$4" >"$S/vm/$id.onboot"
          echo "VMONBOOT $id $4" >>"$S/events.log"
        elif [[ $3 =~ ^--net[0-9]+$ && -n ${4:-} ]]; then
          echo "$4" >"$S/vm/$id.${3#--}"
          echo "VMLINK $id ${3#--} $4" >>"$S/events.log"
        else
          exit 2
        fi
        ;;
      guest)
        # qm guest cmd <id> ping|fsfreeze-freeze|fsfreeze-thaw
        [[ $2 == cmd && -n ${3:-} && -n ${4:-} ]] || exit 2
        id=$3
        maybe_fail "qm.guest.$4"
        [[ -f "$S/vm/$id.agent" && $(cat "$S/vm/$id.agent") == up ]] || exit 1
        case $4 in
          ping) echo "{}" ;;
          fsfreeze-freeze)
            echo frozen >"$S/vm/$id.frozen"
            echo "VMFSFREEZE $id" >>"$S/events.log"
            echo "1"
            ;;
          fsfreeze-thaw)
            rm -f "$S/vm/$id.frozen"
            echo "VMFSTHAW $id" >>"$S/events.log"
            echo "1"
            ;;
          *) exit 2 ;;
        esac
        ;;
      *) exit 2 ;;
    esac
    ;;
  pct)
    sub=$1 id=$2
    ctd="$S/ct/$id"
    ctroot="${VM2LXC_CT_ROOT:?VM2LXC_CT_ROOT not set}/$id/rootfs"
    gone() { echo "Configuration file 'nodes/fake/lxc/$id.conf' does not exist" >&2; exit 2; }
    [[ -z ${FAKE_SLEEP_PCT:-} ]] || sleep "$FAKE_SLEEP_PCT"
    case $sub in
      status)
        maybe_fail pct.status
        [[ -f $ctd/conf ]] || gone
        echo "status: $(cat "$ctd/state")"
        ;;
      config)
        [[ -f $ctd/conf ]] || gone
        cat "$ctd/conf"
        ;;
      create)
        maybe_fail pct.create
        tarball=$3
        shift 3
        [[ -f $tarball ]] || { echo "pct: archive $tarball not found" >&2; exit 1; }
        [[ -f $ctd/conf ]] && { echo "CT $id already exists" >&2; exit 255; }
        mkdir -p "$ctd" "$ctroot"
        : >"$ctd/conf"
        while (($#)); do
          printf '%s: %s\n' "${1#--}" "$2" >>"$ctd/conf"
          shift 2
        done
        tar -xpf "$tarball" -C "$ctroot" --numeric-owner || { echo "pct: extraction failed" >&2; exit 1; }
        echo stopped >"$ctd/state"
        echo "CTCREATED $id" >>"$S/events.log"
        ;;
      mount)
        maybe_fail pct.mount
        [[ -z ${FAKE_SLEEP_PCT_MOUNT:-} ]] || sleep "$FAKE_SLEEP_PCT_MOUNT"
        [[ -f $ctd/conf ]] || gone
        while read -r key val; do
          [[ $key == mp[0-9]*: ]] || continue
          mp=${val##*mp=}
          mp=${mp%%,*}
          mkdir -p "$ctroot$mp/lost+found"
          : >"$ctroot$mp/lost+found/owned-by-the-volume" # created together with the volume; the source's must never replace it
          [[ -n ${FAKE_NO_MP_MOUNT:-} ]] || printf 'ctvol|%s|ext4|rw\n' "$ctroot$mp" >>"$S/mounts"
        done <"$ctd/conf"
        : >"$ctd/mounted"
        echo "CTMOUNTED $id" >>"$S/events.log"
        ;;
      unmount)
        [[ -f $ctd/conf ]] || gone
        if [[ -f $S/mounts ]]; then grep -v "^ctvol|$ctroot" "$S/mounts" >"$S/mounts.new" || true; mv "$S/mounts.new" "$S/mounts"; fi
        rm -f "$ctd/mounted"
        echo "CTUNMOUNTED $id" >>"$S/events.log"
        ;;
      start)
        maybe_fail pct.start
        [[ -f $ctd/conf ]] || gone
        echo running >"$ctd/state"
        echo "CTSTARTED $id" >>"$S/events.log"
        ;;
      stop)
        [[ -f $ctd/conf ]] || gone
        echo stopped >"$ctd/state"
        echo "CTSTOPPED $id" >>"$S/events.log"
        ;;
      destroy)
        maybe_fail pct.destroy
        [[ $3 == --purge ]] || exit 2
        [[ -f $ctd/conf ]] || gone
        [[ $(cat "$ctd/state") == running ]] && { echo "CT $id is running" >&2; exit 255; }
        wipe "$ctd"
        wipe "${VM2LXC_CT_ROOT}/$id"
        echo "CTDESTROYED $id" >>"$S/events.log"
        ;;
      exec)
        maybe_fail pct.exec
        [[ -f $ctd/conf ]] || gone
        [[ $(cat "$ctd/state") == running ]] || { echo "CT $id is not running" >&2; exit 255; }
        [[ ${3:-} == -- ]] || { echo "fake pct exec: missing --" >&2; exit 2; }
        shift 3
        cmd_str="$*"
        case $cmd_str in
          "systemctl is-system-running")
            if [[ -f $ctd/exec.systemd-state ]]; then cat "$ctd/exec.systemd-state"; else echo running; fi
            ;;
          "systemctl --failed --no-legend --plain")
            if [[ -f $ctd/exec.systemd-failed ]]; then cat "$ctd/exec.systemd-failed"; fi
            ;;
          "rc-status -s")
            if [[ -f $ctd/exec.openrc-status ]]; then cat "$ctd/exec.openrc-status"; else exit 127; fi
            ;;
          "ip -br addr show")
            if [[ -f $ctd/exec.ip-addr ]]; then cat "$ctd/exec.ip-addr"; else
              printf 'lo               UNKNOWN        127.0.0.1/8 ::1/128\neth0@if2         UP             10.0.0.228/24\n'
            fi
            ;;
          "ip route show default")
            if [[ -f $ctd/exec.ip-route ]]; then cat "$ctd/exec.ip-route"; else
              echo "default via 10.0.0.1 dev eth0 proto dhcp"
            fi
            ;;
          "df -hP")
            if [[ -f $ctd/exec.df ]]; then
              cat "$ctd/exec.df"
            else
              printf 'Filesystem      Size  Used Avail Use%% Mounted on\n/dev/pve/subvol  32G  1.2G   30G   4%% /\n'
              while read -r key val; do
                [[ $key == mp[0-9]*: ]] || continue
                mp=${val##*mp=}
                mp=${mp%%,*}
                printf '/dev/pve/mpvol  200G  1.0G  199G   1%% %s\n' "$mp"
              done <"$ctd/conf"
            fi
            ;;
          "ss -tuln")
            if [[ -f $ctd/exec.ss-ports ]]; then cat "$ctd/exec.ss-ports"; else
              printf 'Netid State  Recv-Q Send-Q Local Address:Port Peer Address:Port\ntcp   LISTEN 0      128    0.0.0.0:22         0.0.0.0:*\n'
            fi
            ;;
          "test -c /dev/net/tun")
            if [[ -f $ctd/exec.no-tun ]]; then exit 1; fi
            exit 0
            ;;
          "tailscale status --json")
            if [[ -f $ctd/exec.tailscale ]]; then cat "$ctd/exec.tailscale"; else echo '{"BackendState":"Running"}'; fi
            ;;
          *)
            echo "fake pct exec: command not allowed: $cmd_str" >&2
            exit 2
            ;;
        esac
        ;;
      *) exit 2 ;;
    esac
    ;;
  blkid)
    # blkid -s UUID|LABEL -o value <device>
    f="$S/blkid/$(enc "$5").$2"
    [[ -f $f ]] || exit 2
    cat "$f"
    ;;
  lxc-usernsexec)
    # no user namespace here: check the two maps, then run the command (a real host tool) as the test user
    [[ $1 == -m && $3 == -m && $5 == -- && $2 == u:0:*:65536 && $4 == g:0:*:65536 ]] || { echo "fake lxc-usernsexec: bad arguments: $*" >&2; exit 2; }
    echo "USERNSEXEC $2" >>"$S/events.log"
    shift 5
    exec "$@"
    ;;

  *)
    echo "fakehost: unknown tool name '$name'" >&2
    exit 99
    ;;
esac
