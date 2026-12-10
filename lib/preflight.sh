# shellcheck shell=bash
# shellcheck disable=SC2034,SC2153  # VMID, VERDICT and friends are set in sibling lib files
# `vm2lxc preflight <vmid>`: read-only convertibility report for one VM.
# It only reads: see lib/pve.sh. Exit code is the verdict (0 green, 10 yellow, 20 red).

cmd_preflight() {
  local vmid
  (($# == 1)) || die "$EXIT_USAGE" "usage: vm2lxc preflight <vmid>"
  vmid=$1
  vmid_valid "$vmid" || die "$EXIT_USAGE" "not a valid VM id: '$vmid' (expected a number, 100 or higher)"
  host_context_load
  findings_reset
  vm_context_load "$vmid" ||
    die "$EXIT_NOINPUT" "VM $vmid not found on node $PVE_NODE_NAME, or its config could not be read (is it a container?)"
  cfg_checks_run
  verdict_compute
  # R40: look inside the disk too, unless the config already rules the VM out or --no-inspect / --dry-run says not to
  INSPECT_OVERLAY_ON=1
  PREFLIGHT_INSPECTED=0
  if [[ $VERDICT == red ]]; then
    GUEST_PENDING_WHY="the VM config already rules it out (RED), so its disk was not looked at"
    guest_checks_run
  elif inspect_overlay "$vmid"; then
    PREFLIGHT_INSPECTED=1
  else
    GUEST_PENDING_WHY=$INSPECT_OVERLAY_WHY
    guest_checks_run
  fi
  verdict_compute
  sizing_collect "$vmid"
  sizing_judge "$(qmc_memory_mb)" "$(qmc_cores)"
  if ((OPT_JSON)); then
    preflight_render_json
  else
    preflight_render
  fi
  exit "$(verdict_exit_code)"
}

verdict_label() { # green|yellow|red -> coloured upper-case word
  case $1 in
    green) printf '%sGREEN%s' "$C_GRN" "$C_RST" ;;
    yellow) printf '%sYELLOW%s' "$C_YEL" "$C_RST" ;;
    red) printf '%sRED%s' "$C_RED" "$C_RST" ;;
    *) printf '%s' "$1" ;;
  esac
}

preflight_banner() {
  local pend_note=""
  if ((N_PENDING > 0)); then
    pend_note="$N_PENDING guest-internal checks were not run (${GUEST_PENDING_WHY})"
  fi
  printf 'VERDICT: %s' "$(verdict_label "$VERDICT")"
  case $VERDICT in
    green)
      if ((N_PENDING > 0)); then
        printf ' (provisional)\n  No blockers in the VM config. %s, so this is not a go-ahead.\n' "$pend_note"
      else
        printf '\n  No blockers in the VM config or inside the guest: all %d guest checks ran.\n' "${#GUEST_RAN[@]}"
      fi
      ;;
    yellow)
      printf '\n  Convertible with caveats: read the YELLOW items below.%s\n' "${pend_note:+ Also: $pend_note.}"
      ;;
    red)
      printf '\n  Cannot be converted as it stands: %d blocker(s) below.\n' "$N_RED"
      ;;
  esac
}

preflight_findings() {
  local level i tag shown=0
  for level in red yellow info; do
    for i in "${!F_LEVEL[@]}"; do
      [[ ${F_LEVEL[$i]} == "$level" ]] || continue
      case $level in
        red) tag="${C_RED}[RED]${C_RST}   " ;;
        yellow) tag="${C_YEL}[YELLOW]${C_RST}" ;;
        *) tag="${C_DIM}[info]${C_RST}  " ;;
      esac
      if [[ ${F_KIND[$i]} == tool ]]; then
        printf '  %s %s (v1 limit)\n' "$tag" "${F_MSG[$i]}"
      else
        printf '  %s %s\n' "$tag" "${F_MSG[$i]}"
      fi
      shown=1
    done
  done
  if ((shown == 0)); then
    printf '  (nothing to report)\n'
  fi
}

preflight_disks() {
  local i key stype what size boot_tag
  for i in "${!D_KEY[@]}"; do
    key=${D_KEY[$i]}
    boot_tag=""
    if [[ $key == "$BOOT_KEY" ]]; then
      boot_tag="  (boot disk)"
    fi
    case ${D_KIND[$i]} in
      data)
        stype=${ST_TYPE[${D_STORAGE[$i]}]:-unknown}
        what="${D_STORAGE[$i]} ($stype)"
        ;;
      cdrom) what="cdrom / empty drive" ;;
      passthrough) what="raw host device" ;;
      efi) what="UEFI variables" ;;
      tpm) what="TPM state" ;;
      unused) what="${D_STORAGE[$i]:-?} (unused)" ;;
      *) what="?" ;;
    esac
    size="-"
    if [[ -n ${D_SIZE_MB[$i]} ]]; then
      size=$(fmt_mb "${D_SIZE_MB[$i]}")
    elif [[ ${D_KIND[$i]} == data ]]; then
      size="?"
    fi
    printf '  %-9s %-28s %-7s -> %s%s\n' "$key" "$what" "$size" "${D_TARGET[$i]}" "$boot_tag"
  done
}

preflight_nics() {
  local i vlan
  if ((${#N_KEY[@]} == 0)); then
    printf '  (no network interfaces)\n'
    return 0
  fi
  for i in "${!N_KEY[@]}"; do
    vlan=""
    if [[ -n ${N_TAG[$i]} ]]; then
      vlan="  VLAN ${N_TAG[$i]}"
    fi
    printf '  %-5s %-8s %-18s bridge %s%s\n' "${N_KEY[$i]}" "${N_MODEL[$i]:-?}" "${N_MAC[$i]:-?}" "${N_BRIDGE[$i]:-?}" "$vlan"
  done
  printf '  The container will keep each MAC (D4); the guest NIC name is read from the guest later.\n'
}

preflight_render() {
  local name total
  name=$(qmc_get name "(unnamed)")
  printf '%svm2lxc preflight %s%s  "%s"\n' "$C_BLD" "$VMID" "$C_RST" "$name"
  printf '  node %s | PVE %s | %s\n\n' "$PVE_NODE_NAME" "${PVE_VERSION:-unknown}" "$(pve_mode_label)"
  preflight_banner
  printf '\nFindings\n'
  preflight_findings
  printf '\nDisks\n'
  preflight_disks
  if total=$(disks_total_mb); then
    printf '  allocated: %s (used space is not measured; the container is sized from the allocation)\n' "$(fmt_mb "$total")"
  fi
  printf '\nNetwork\n'
  preflight_nics
  printf '\nSizing\n'
  sizing_print
  printf '\nGuest checks\n'
  if ((${#GUEST_PENDING[@]} > 0)); then
    printf '  %d not checked (%s): %s\n' \
      "${#GUEST_PENDING[@]}" "$GUEST_PENDING_WHY" "$(printf '%s, ' "${GUEST_PENDING[@]}" | sed 's/, $//')"
  fi
  if ((${#GUEST_RAN[@]} > 0)); then
    printf '  %d ran: %s\n' "${#GUEST_RAN[@]}" "${GUEST_RAN[*]}"
  fi
  if ((PREFLIGHT_INSPECTED)); then
    printf '\nNothing was changed. The disk was looked at through a read-only snapshot, which is already removed again.\n'
  else
    printf '\nNothing was changed: no disk was looked at, only the VM config was read.\n'
  fi
}

preflight_render_json() {
  local name i findings_j disks_j nics_j ran_j pend_j fx_bool=false insp_bool=false
  local total_mb="" sz_saved
  name=$(qmc_get name "(unnamed)")
  pve_fixture_mode && fx_bool=true
  ((PREFLIGHT_INSPECTED)) && insp_bool=true
  total_mb=$(disks_total_mb 2>/dev/null) || total_mb=""
  sz_saved=$(sizing_saved_mb)

  findings_j=$(
    for i in "${!F_LEVEL[@]}"; do
      jq -n --arg level "${F_LEVEL[$i]}" --arg id "${F_ID[$i]}" --arg kind "${F_KIND[$i]}" --arg msg "${F_MSG[$i]}" \
        '{level:$level, id:$id, kind:$kind, message:$msg}'
    done | jq -s '.'
  )
  disks_j=$(
    for i in "${!D_KEY[@]}"; do
      local st="${D_STORAGE[$i]}" stype="" boot_b=false
      [[ -n $st ]] && stype="${ST_TYPE[$st]:-unknown}"
      [[ ${D_KEY[$i]} == "$BOOT_KEY" ]] && boot_b=true
      jq -n --arg key "${D_KEY[$i]}" --arg kind "${D_KIND[$i]}" --arg storage "$st" --arg stype "$stype" \
        --arg vol "${D_VOL[$i]}" --arg size_mb "${D_SIZE_MB[$i]}" --arg target "${D_TARGET[$i]}" --argjson boot "$boot_b" \
        '{key:$key, kind:$kind, storage:(if $storage == "" then null else $storage end),
          storage_type:(if $stype == "" then null else $stype end),
          volume:(if $vol == "" then null else $vol end),
          size_mb:(if $size_mb == "" then null else ($size_mb | tonumber) end),
          target:$target, boot:$boot}'
    done | jq -s '.'
  )
  nics_j=$(
    for i in "${!N_KEY[@]}"; do
      jq -n --arg key "${N_KEY[$i]}" --arg model "${N_MODEL[$i]}" --arg mac "${N_MAC[$i]}" \
        --arg bridge "${N_BRIDGE[$i]}" --arg vlan "${N_TAG[$i]}" \
        '{key:$key, model:(if $model == "" then null else $model end),
          mac:(if $mac == "" then null else $mac end),
          bridge:(if $bridge == "" then null else $bridge end),
          vlan:(if $vlan == "" then null else ($vlan | tonumber) end)}'
    done | jq -s '.'
  )
  ran_j=$(printf '%s\n' "${GUEST_RAN[@]}" | jq -R 'select(length > 0)' | jq -s '.')
  pend_j=$(printf '%s\n' "${GUEST_PENDING[@]}" | jq -R 'select(length > 0)' | jq -s '.')

  jq -n \
    --arg version "$VM2LXC_VERSION" \
    --arg node "$PVE_NODE_NAME" \
    --arg pve_version "${PVE_VERSION:-}" \
    --argjson fixture_mode "$fx_bool" \
    --argjson vmid "$VMID" \
    --arg name "$name" \
    --arg verdict "$VERDICT" \
    --argjson inspected "$insp_bool" \
    --arg pending_reason "$( ((N_PENDING > 0)) && printf '%s' "$GUEST_PENDING_WHY" )" \
    --argjson n_red "$N_RED" --argjson n_yellow "$N_YELLOW" --argjson n_info "$N_INFO" --argjson n_pending "$N_PENDING" \
    --argjson findings "$findings_j" \
    --argjson disks "$disks_j" \
    --arg total_mb "$total_mb" \
    --argjson nics "$nics_j" \
    --arg sz_tf "${SZ[tf]:-}" --arg sz_span "${SZ[span_min]:-}" --arg sz_dens "${SZ[density]:-}" \
    --arg sz_conf "${SZ[confidence]:-unavailable}" --arg sz_mode "${SZ[mode]:-keep}" \
    --arg sz_near "${SZ[near_max]:-0}" --arg sz_mp95 "${SZ[mem_p95]:-}" --arg sz_mmax "${SZ[mem_max]:-}" \
    --arg sz_mcur "${SZ[cur_mem]:-}" --arg sz_mlean "${SZ[mem_lean]:-}" --arg sz_mrec "${SZ[mem_rec]:-}" \
    --argjson sz_saved "$sz_saved" \
    --arg sz_cp95 "${SZ[cpu_p95]:-}" --arg sz_cmax "${SZ[cpu_max]:-}" --arg sz_ccur "${SZ[cur_cores]:-}" \
    --arg sz_clean "${SZ[cpu_lean]:-}" --arg sz_crec "${SZ[cpu_rec]:-}" --arg sz_note "${SZ[note]% }" \
    --arg g_id "${GUEST_OS_ID:-}" --arg g_pretty "${GUEST_OS_PRETTY:-}" --arg g_ostype "${GUEST_OSTYPE:-unmanaged}" \
    --argjson g_ts "$( ((GUEST_HAS_TAILSCALE)) && echo true || echo false )" \
    --argjson g_ci "$( ((GUEST_HAS_CLOUDINIT)) && echo true || echo false )" \
    --argjson g_ran "$ran_j" --argjson g_pend "$pend_j" \
    'def numornull: if . == "" or . == "-" then null else tonumber end;
     {
       version: $version,
       command: "preflight",
       node: $node,
       pve_version: (if $pve_version == "" then null else $pve_version end),
       fixture_mode: $fixture_mode,
       vmid: $vmid,
       name: $name,
       verdict: $verdict,
       inspected: $inspected,
       pending_reason: (if $pending_reason == "" then null else $pending_reason end),
       counts: {red: $n_red, yellow: $n_yellow, info: $n_info, pending: $n_pending},
       findings: $findings,
       disks: $disks,
       allocated_disk_mb: ($total_mb | numornull),
       nics: $nics,
       sizing: {
         timeframe: (if $sz_tf == "" then null else $sz_tf end),
         span_min: ($sz_span | numornull),
         density_pct: ($sz_dens | numornull),
         confidence: $sz_conf,
         mode: $sz_mode,
         near_max: ($sz_near == "1"),
         mem_p95_mb: ($sz_mp95 | numornull),
         mem_max_mb: ($sz_mmax | numornull),
         mem_current_mb: ($sz_mcur | numornull),
         mem_lean_mb: ($sz_mlean | numornull),
         mem_recommended_mb: ($sz_mrec | numornull),
         mem_saved_mb: $sz_saved,
         cpu_p95_c100: ($sz_cp95 | numornull),
         cpu_max_c100: ($sz_cmax | numornull),
         cpu_current: ($sz_ccur | numornull),
         cpu_lean: ($sz_clean | numornull),
         cpu_recommended: ($sz_crec | numornull),
         note: (if $sz_note == "" then null else $sz_note end)
       },
       guest: {
         os_id: (if $g_id == "" then null else $g_id end),
         os_pretty: (if $g_pretty == "" then null else $g_pretty end),
         ostype: $g_ostype,
         has_tailscale: $g_ts,
         has_cloudinit: $g_ci,
         ran: $g_ran,
         pending: $g_pend
       }
     }'
}
