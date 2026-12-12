# shellcheck shell=bash
# shellcheck disable=SC2034,SC2153  # globals are shared with sibling lib files
# `vm2lxc status` (Decision D10: soak period & run dashboard) and
# `vm2lxc verify <ct>` (Decision D12: post-conversion verification & dual-run safety audit).
#
# Both commands are 100% READ-ONLY: they never create, modify, start, stop or destroy any VM,
# container, snapshot or file. Every container probe goes through ct_probe in lib/hostexec.sh
# behind Rail R43 (closed allowlist of fixed read-only diagnostic commands).

# Current epoch seconds, with a deterministic test seam gated on fixture/test mode (R19).
status_now_epoch() {
  if [[ ( ${VM2LXC_TEST_EXEC:-} == 1 || -n ${VM2LXC_FIXTURE_DIR:-} ) && ${VM2LXC_NOW:-} =~ ^[0-9]+$ ]]; then
    printf '%s' "$VM2LXC_NOW"
  else
    date +%s
  fi
}

status_fmt_age() { # <seconds>
  local sec=$1 d h m
  ((sec < 0)) && sec=0
  d=$((sec / 86400))
  h=$(((sec % 86400) / 3600))
  m=$(((sec % 3600) / 60))
  if ((d > 0)); then
    printf '%dd %dh' "$d" "$h"
  elif ((h > 0)); then
    printf '%dh %dm' "$h" "$m"
  else
    printf '%dm' "$m"
  fi
}

cmd_status() {
  local soak_days=$OPT_SOAK_DAYS now lock_held=0 run created_utc age_sec age_days age_txt soak_sec soak_state
  local n open_steps
  local -a committed=() open=() comm_rows=() open_rows=()
  (($# == 0)) || die "$EXIT_USAGE" "usage: vm2lxc status [--soak-days N] [--json]"
  [[ $soak_days =~ ^[0-9]{1,4}$ ]] || die "$EXIT_USAGE" "--soak-days must be a whole number of days (0-9999)"

  now=$(status_now_epoch)
  soak_sec=$((10#$soak_days * 86400))
  if [[ -e $(state_dir)/lock ]] && ! flock -n "$(state_dir)/lock" true 2>/dev/null; then
    lock_held=1
  fi

  mapfile -t committed < <(runs_committed)
  mapfile -t open < <(runs_open)

  for run in "${committed[@]}"; do
    journal_load "$run" 2>/dev/null || continue
    [[ -n $JL_CT ]] || continue
    if [[ $RUN_EPOCH =~ ^[0-9]+$ ]]; then
      age_sec=$((now - RUN_EPOCH))
      ((age_sec < 0)) && age_sec=0
      age_days=$((age_sec / 86400))
      age_txt=$(status_fmt_age "$age_sec")
      created_utc=$(date -u -d "@$RUN_EPOCH" '+%Y-%m-%d %H:%M UTC' 2>/dev/null || printf '%s' "$RUN_EPOCH")
      if ((age_sec >= soak_sec)); then
        soak_state=complete
      else
        soak_state=soaking
      fi
    else
      age_sec=0 age_days=0 age_txt="unknown" created_utc="unknown" soak_state=unknown
    fi
    comm_rows+=("$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
      "$JL_CT" "${RUN_VMID:-?}" "$run" "${RUN_EPOCH:-0}" "$created_utc" "$age_sec" "$age_days" "$age_txt" "$soak_state")")
  done

  for run in "${open[@]}"; do
    journal_load "$run" 2>/dev/null || continue
    open_steps=0
    for ((n = 1; n <= JL_N; n++)); do
      [[ -n ${JL_KIND[$n]:-} && ${JL_STATE[$n]:-} != UNDONE && ${JL_STATE[$n]:-} != FOREIGN && ${JL_STATE[$n]:-} != KEPT ]] && open_steps=$((open_steps + 1))
    done
    open_rows+=("$(printf '%s\t%s\t%s' "$run" "${RUN_VMID:-?}" "$open_steps")")
  done

  if ((OPT_JSON)); then
    local comm_j="[]" open_j="[]" lock_b=false
    local ct vm r ep utc asec adays atxt sstate stp
    ((lock_held)) && lock_b=true
    if ((${#comm_rows[@]} > 0)); then
      comm_j=$(
        for r in "${comm_rows[@]}"; do
          IFS=$'\t' read -r ct vm run ep utc asec adays atxt sstate <<<"$r"
          jq -n --argjson ctid "$ct" --arg vmid "$vm" --arg run_id "$run" \
            --argjson created_epoch "$ep" --arg created_utc "$utc" \
            --argjson age_sec "$asec" --argjson age_days "$adays" --arg age_human "$atxt" \
            --argjson soak_days "$((10#$soak_days))" --arg soak_state "$sstate" \
            '{ctid:$ctid, vmid:(if ($vmid | test("^[0-9]+$")) then ($vmid | tonumber) else null end),
              run_id:$run_id, created_epoch:$created_epoch, created_utc:$created_utc,
              age_sec:$age_sec, age_days:$age_days, age_human:$age_human,
              soak_days:$soak_days, soak_state:$soak_state}'
        done | jq -s '.'
      )
    fi
    if ((${#open_rows[@]} > 0)); then
      open_j=$(
        for r in "${open_rows[@]}"; do
          IFS=$'\t' read -r run vm stp <<<"$r"
          jq -n --arg run_id "$run" --arg vmid "$vm" --argjson open_steps "$stp" \
            '{run_id:$run_id, vmid:(if ($vmid | test("^[0-9]+$")) then ($vmid | tonumber) else null end), open_steps:$open_steps}'
        done | jq -s '.'
      )
    fi
    jq -n --arg version "$VM2LXC_VERSION" --arg state_dir "$(state_dir)" \
      --argjson lock_held "$lock_b" --argjson soak_days "$((10#$soak_days))" \
      --argjson conversions "$comm_j" --argjson unfinished_runs "$open_j" \
      '{version:$version, command:"status", state_dir:$state_dir, lock_held:$lock_held,
        soak_days:$soak_days, conversions:$conversions, unfinished_runs:$unfinished_runs}'
    return 0
  fi

  printf '%svm2lxc status%s  (state: %s | soak window: %d day(s))\n' "$C_BLD" "$C_RST" "$(state_dir)" "$((10#$soak_days))"
  if ((lock_held)); then
    printf '  %sLock:%s HELD right now (another vm2lxc run is active)\n' "$C_YEL" "$C_RST"
  else
    printf '  Lock: idle\n'
  fi

  printf '\nActive conversions (undoable)\n'
  if ((${#comm_rows[@]} == 0)); then
    printf '  (none)\n'
  else
    local ct vm r ep utc asec adays atxt sstate badge
    printf '  %-6s %-6s %-18s %-19s %-10s %s\n' CTID VMID RUN 'CONVERTED (UTC)' AGE SOAK
    for r in "${comm_rows[@]}"; do
      IFS=$'\t' read -r ct vm run ep utc asec adays atxt sstate <<<"$r"
      case $sstate in
        complete) badge="${C_GRN}SOAK COMPLETE (>= ${soak_days}d): retire VM $vm by hand, or vm2lxc undo $ct --yes${C_RST}" ;;
        soaking) badge="${C_YEL}soaking (${adays}d / ${soak_days}d)  verify: vm2lxc verify $ct${C_RST}" ;;
        *) badge="unknown timestamp" ;;
      esac
      printf '  %-6s %-6s %-18s %-19s %-10s %s\n' "$ct" "$vm" "$run" "$utc" "$atxt" "$badge"
    done
    printf '\n  Note: vm2lxc never deletes a source VM. After soak completes, retire the VM yourself if satisfied.\n'
  fi

  printf '\nUnfinished / crashed runs\n'
  if ((${#open_rows[@]} == 0)); then
    printf '  (none)\n'
  else
    local vm stp
    for r in "${open_rows[@]}"; do
      IFS=$'\t' read -r run vm stp <<<"$r"
      printf '  %s[OPEN]%s run %s (VM %s): %s step(s) left -> run: vm2lxc cleanup --yes\n' "$C_RED" "$C_RST" "$run" "$vm" "$stp"
    done
  fi
  return 0
}

# --- verify <ct>: post-conversion audit & dual-run safety check (Decision D12, Rail R43) --------------------

V_LEVEL=() V_ID=() V_MSG=()
V_PASS=0 V_WARN=0 V_FAIL=0 V_INFO=0 V_VERDICT=pass

verify_reset() {
  V_LEVEL=() V_ID=() V_MSG=()
  V_PASS=0 V_WARN=0 V_FAIL=0 V_INFO=0 V_VERDICT=pass
}

verify_add() { # <pass|warn|fail|info> <id> <message>
  local lvl=$1 id=$2 msg=$3
  sanitize_text "$msg"
  msg=$REPLY
  V_LEVEL+=("$lvl") V_ID+=("$id") V_MSG+=("$msg")
  case $lvl in
    pass) V_PASS=$((V_PASS + 1)) ;;
    warn) V_WARN=$((V_WARN + 1)) ;;
    fail) V_FAIL=$((V_FAIL + 1)) ;;
    info) V_INFO=$((V_INFO + 1)) ;;
  esac
}

verify_compute() {
  if ((V_FAIL > 0)); then
    V_VERDICT=fail
  elif ((V_WARN > 0)); then
    V_VERDICT=warn
  else
    V_VERDICT=pass
  fi
}

verify_exit_code() {
  case $V_VERDICT in
    fail) printf '%s' "$EXIT_RED" ;;
    warn) printf '%s' "$EXIT_YELLOW" ;;
    *) printf '%s' "$EXIT_OK" ;;
  esac
}

cmd_verify() {
  local ct run ct_st vm_st cfg line mp mac i tag unpriv="" has_tun=0
  local -a expected_mps=()
  (($# == 1)) || die "$EXIT_USAGE" "usage: vm2lxc verify <ct> [--json]"
  ct=$1
  [[ $ct =~ $RE_CTID ]] || die "$EXIT_USAGE" "not a valid container id: '$ct' (expected a number, 100 or higher)"
  run=$(committed_run_for_ct "$ct") ||
    die "$EXIT_NOINPUT" "no open vm2lxc conversion created container $ct (nothing to verify)"
  journal_load "$run" || die "$EXIT_NOINPUT" "the journal of run $run cannot be read"
  exec_guard

  verify_reset

  # 1. Container existence & state
  ct_st=$(ct_state "$ct" 2>/dev/null) || ct_st=error
  case $ct_st in
    running | stopped)
      verify_add pass ct-exists "container $ct exists (state: $ct_st)"
      ;;
    absent)
      verify_add fail ct-exists "container $ct no longer exists on this host, though run $run is still open"
      ;;
    *)
      verify_add fail ct-exists "could not determine state of container $ct"
      ;;
  esac

  # 2. Ownership tag
  if [[ $ct_st == running || $ct_st == stopped ]]; then
    if ct_is_ours "$ct" 2>/dev/null; then
      verify_add pass ct-tag "container $ct carries ownership tag vm2lxc-$run"
    else
      verify_add fail ct-tag "container $ct does NOT carry ownership tag vm2lxc-$run (undo would refuse to touch it)"
    fi
  fi

  # 3. Dual-run conflict guard (CRITICAL)
  vm_st=$(vm_status "$RUN_VMID" 2>/dev/null) || vm_st=unknown
  if [[ $ct_st == running && $vm_st == running ]]; then
    verify_add fail dual-run "CRITICAL: BOTH container $ct AND source VM $RUN_VMID are RUNNING at the same time (duplicate MAC / Tailscale node conflict)! Stop one immediately."
  elif [[ $ct_st == running && $vm_st == stopped ]]; then
    verify_add pass dual-run "container $ct is running and source VM $RUN_VMID is stopped (clean cutover)"
  elif [[ $ct_st == stopped && $vm_st == stopped ]]; then
    verify_add warn dual-run "container $ct is stopped (not yet cut over); run 'pct start $ct' then re-run 'vm2lxc verify $ct' for live checks"
  elif [[ $ct_st == stopped && $vm_st == running ]]; then
    verify_add warn dual-run "container $ct is stopped while source VM $RUN_VMID is still running"
  else
    verify_add warn dual-run "could not confirm dual-run safety (container: $ct_st, VM $RUN_VMID: $vm_st)"
  fi

  # 4. Source VM autostart safety + config parity
  local vm_loaded=0
  if vm_context_load "$RUN_VMID" 2>/dev/null; then
    vm_loaded=1
    if [[ $(qmc_get onboot 0) == 1 ]]; then
      verify_add warn vm-onboot "source VM $RUN_VMID has onboot=1: it would boot beside container $ct after a host reboot (turn off autostart on VM $RUN_VMID)"
    else
      verify_add pass vm-onboot "source VM $RUN_VMID has onboot=0 (will not auto-start beside container $ct)"
    fi
    local nkey n_total=0 n_down=0
    while IFS= read -r nkey; do
      [[ -n $nkey ]] || continue
      n_total=$((n_total + 1))
      if [[ ",${QMC[$nkey]:-}," == *",link_down=1,"* ]]; then n_down=$((n_down + 1)); fi
    done < <(qmc_keys '^net[0-9]+$')
    if ((n_total > 0)); then
      if ((n_down == n_total)); then
        verify_add pass vm-link "source VM $RUN_VMID NIC(s) held link_down=1 ($n_down/$n_total safe against accidental MAC collision)"
      else
        verify_add info vm-link "source VM $RUN_VMID has $((n_total - n_down))/$n_total NIC(s) without link_down=1 (keep VM stopped during soak)"
      fi
    fi
  else
    verify_add info vm-onboot "source VM $RUN_VMID config could not be read for parity checks"
  fi

  # 5. Container config parity (MACs, mount points, unprivileged, /dev/net/tun)
  if [[ $ct_st == running || $ct_st == stopped ]] && cfg=$(ct_config "$ct" 2>/dev/null); then
    unpriv=$(awk -F': ' '$1 == "unprivileged" { print $2; exit }' <<<"$cfg")
    verify_add info ct-mode "container isolation: $([[ $unpriv == 1 ]] && echo unprivileged || echo privileged)"
    if grep -qE '^dev[0-9]+: .*/dev/net/tun' <<<"$cfg"; then
      has_tun=1
      verify_add info ct-tun "container config maps /dev/net/tun"
    fi
    while IFS= read -r line; do
      [[ $line =~ ^mp[0-9]+:[[:space:]].*mp=(/[^,[:space:]]+) ]] && expected_mps+=("${BASH_REMATCH[1]}")
    done <<<"$cfg"
    if ((vm_loaded)); then
      local miss_mac=0
      for i in "${!N_MAC[@]}"; do
        mac=${N_MAC[$i]}
        [[ -n $mac ]] || continue
        if ! grep -qi "hwaddr=$mac" <<<"$cfg"; then
          miss_mac=$((miss_mac + 1))
          verify_add warn mac-parity "source VM $RUN_VMID MAC $mac (${N_KEY[$i]}) is not present in container $ct config"
        fi
      done
      if ((${#N_MAC[@]} > 0 && miss_mac == 0)); then
        verify_add pass mac-parity "container $ct matches all ${#N_MAC[@]} source VM MAC address(es)"
      fi
    fi
  fi

  # 6. Live runtime probes inside the running container (Rail R43)
  if [[ $ct_st == running ]]; then
    local out rc=0
    # 6a. Init health (systemd or OpenRC)
    out=$(ct_probe "$ct" systemd-state 2>/dev/null) || rc=$?
    case ${out%%$'\n'*} in
      running)
        verify_add pass runtime-init "systemd state: running (0 failed units)"
        ;;
      degraded)
        local failed_units
        failed_units=$(ct_probe "$ct" systemd-failed 2>/dev/null | awk '{ print $1 }' | tr '\n' ' ')
        verify_add warn runtime-init "systemd state: degraded (failed units: ${failed_units% })"
        ;;
      starting | initializing)
        verify_add warn runtime-init "systemd state: ${out%%$'\n'*} (container is still booting)"
        ;;
      *)
        rc=0
        out=$(ct_probe "$ct" openrc-status 2>/dev/null) || rc=$?
        if ((rc == 0)) && [[ -n $out ]]; then
          verify_add pass runtime-init "OpenRC init responded inside container $ct"
        else
          verify_add info runtime-init "could not query systemd or OpenRC state inside container $ct"
        fi
        ;;
    esac

    # 6b. Network interfaces & default route
    rc=0
    out=$(ct_probe "$ct" ip-addr 2>/dev/null) || rc=$?
    if ((rc == 0)) && [[ -n $out ]]; then
      local up_nics
      up_nics=$(awk '$1 != "lo" && $2 == "UP" && NF >= 3 { printf "%s(%s) ", $1, $3 }' <<<"$out")
      if [[ -n $up_nics ]]; then
        verify_add pass runtime-net "network UP with address: ${up_nics% }"
      else
        verify_add warn runtime-net "no non-loopback interface is UP with an IP address inside container $ct"
      fi
    else
      verify_add warn runtime-net "could not query interfaces inside container $ct (ip -br addr show)"
    fi
    rc=0
    out=$(ct_probe "$ct" ip-route 2>/dev/null) || rc=$?
    if ((rc == 0)) && [[ $out == *default* ]]; then
      verify_add pass runtime-route "default route present (${out%%$'\n'*})"
    else
      verify_add warn runtime-route "no default route found inside container $ct"
    fi

    # 6c. Mount points
    rc=0
    out=$(ct_probe "$ct" df 2>/dev/null) || rc=$?
    if ((rc == 0)) && [[ -n $out ]]; then
      local miss_mp=0
      for mp in "${expected_mps[@]}"; do
        if ! awk -v m="$mp" 'NR > 1 && $NF == m { f = 1 } END { exit !f }' <<<"$out"; then
          verify_add fail runtime-mounts "expected extra volume mount point '$mp' is NOT mounted inside container $ct"
          miss_mp=$((miss_mp + 1))
        fi
      done
      if ((miss_mp == 0)); then
        verify_add pass runtime-mounts "all expected filesystems mounted (/ plus ${#expected_mps[@]} extra mount point(s))"
      fi
    else
      verify_add warn runtime-mounts "could not read mounted filesystems (df -hP)"
    fi

    # 6d. /dev/net/tun if configured
    if ((has_tun)); then
      if ct_probe "$ct" tun-dev >/dev/null 2>&1; then
        verify_add pass runtime-tun "/dev/net/tun is present as a character device inside container $ct"
      else
        verify_add fail runtime-tun "/dev/net/tun is configured on container $ct but missing inside it"
      fi
    fi

    # 6e. Listening ports summary (informational)
    rc=0
    out=$(ct_probe "$ct" ss-ports 2>/dev/null) || rc=$?
    if ((rc == 0)) && [[ -n $out ]]; then
      local n_listen
      n_listen=$(awk 'NR > 1 && ($2 == "LISTEN" || $1 == "udp") { c++ } END { print c + 0 }' <<<"$out")
      verify_add info runtime-ports "$n_listen listening socket(s) reported by ss -tuln"
    fi
  fi

  verify_compute

  if ((OPT_JSON)); then
    local checks_j="[]"
    if ((${#V_LEVEL[@]} > 0)); then
      checks_j=$(
        for i in "${!V_LEVEL[@]}"; do
          jq -n --arg level "${V_LEVEL[$i]}" --arg id "${V_ID[$i]}" --arg msg "${V_MSG[$i]}" \
            '{level:$level, id:$id, message:$msg}'
        done | jq -s '.'
      )
    fi
    jq -n --arg version "$VM2LXC_VERSION" --argjson ctid "$ct" \
      --arg vmid "${RUN_VMID:-}" --arg run_id "$run" \
      --arg ct_state "$ct_st" --arg vm_state "$vm_st" \
      --arg verdict "$V_VERDICT" \
      --argjson pass "$V_PASS" --argjson warn "$V_WARN" --argjson fail "$V_FAIL" --argjson info "$V_INFO" \
      --argjson checks "$checks_j" \
      '{version:$version, command:"verify", ctid:$ctid,
        vmid:(if ($vmid | test("^[0-9]+$")) then ($vmid | tonumber) else null end),
        run_id:$run_id, ct_state:$ct_state, vm_state:$vm_state, verdict:$verdict,
        counts:{pass:$pass, warn:$warn, fail:$fail, info:$info}, checks:$checks}'
    exit "$(verify_exit_code)"
  fi

  printf '%svm2lxc verify %s%s  (run %s, source VM %s)\n' "$C_BLD" "$ct" "$C_RST" "$run" "$RUN_VMID"
  local vcolor
  case $V_VERDICT in
    pass) vcolor=$C_GRN ;;
    warn) vcolor=$C_YEL ;;
    *) vcolor=$C_RED ;;
  esac
  printf 'VERDICT: %s%s%s  (%d pass, %d warn, %d fail, %d info)\n\n' \
    "$vcolor" "${V_VERDICT^^}" "$C_RST" "$V_PASS" "$V_WARN" "$V_FAIL" "$V_INFO"
  for i in "${!V_LEVEL[@]}"; do
    case ${V_LEVEL[$i]} in
      pass) tag="${C_GRN}[PASS]${C_RST}" ;;
      warn) tag="${C_YEL}[WARN]${C_RST}" ;;
      fail) tag="${C_RED}[FAIL]${C_RST}" ;;
      *) tag="${C_DIM}[info]${C_RST}" ;;
    esac
    printf '  %s %-15s %s\n' "$tag" "${V_ID[$i]}" "${V_MSG[$i]}"
  done
  printf '\nNothing was changed: verify is read-only.\n'
  exit "$(verify_exit_code)"
}
