# shellcheck shell=bash
# shellcheck disable=SC2034,SC2153  # globals are shared with the other lib files
# `vm2lxc menu`, and bare `vm2lxc` at a terminal: the interactive front-end (decision D7). Design and rails:
# docs/menu.html (R30-R38).
#
# The menu is a FRONT-END and nothing else (R30): it asks, it shows plans, and then it runs this same binary with
# the same flags you could type yourself. It has no code path of its own that touches the host. The one place that
# adds --yes is menu_execute, reached only after an explicit "Continue" (or, unattended, answers `continue=yes`
# AND --yes on the command line). Esc, Back, Quit, the end of input and a refused plan all end in "nothing ran".

MENU_GLOBALS=()
MENU_RC=0

# the flags every engine call gets from the menu's own command line
menu_globals() {
  MENU_GLOBALS=()
  if [[ -n $OPT_NODE ]]; then MENU_GLOBALS+=(--node "$OPT_NODE"); fi
  if ((OPT_DRY_RUN)); then MENU_GLOBALS+=(--dry-run); fi
}

# menu_cmdline <args...>: the equivalent command line, shell-quoted, as it is shown on the review screen (R30)
menu_cmdline() {
  local out=vm2lxc a
  for a in "$@"; do out+=" $(printf '%q' "$a")"; done
  printf '%s' "$out"
}

# menu_plan <args...>: run the engine WITHOUT --yes (a plan changes nothing); output into $UI_TMP/plan.txt, exit code in MENU_RC
menu_plan() {
  local a
  for a in "$@"; do
    [[ $a != --yes ]] || die "$EXIT_USAGE" "internal error: a plan was asked to run with --yes"
  done
  MENU_RC=0
  "$VM2LXC_SELF" "${MENU_GLOBALS[@]}" "$@" >"$UI_TMP/plan.txt" 2>&1 </dev/null || MENU_RC=$?
}

# menu_execute <action> <title> <args...>: THE one place that adds --yes (R31)
menu_execute() {
  local action=$1 title=$2
  shift 2
  ui_run "$action" "$title" "$UI_TMP/run.log" -- "${MENU_GLOBALS[@]}" "$@" --yes
}

# menu_result_summary <command> <subject> <args...>: the top of the result screen. Plain words, the exact commands to
# type next, and the warnings that matter. It states what the run did from the exit code and from the facts the engine
# printed, never from hope; the full log follows it in the same box.
menu_result_summary() {
  local cmd=${1:-} subject=${2:-} rc=$UI_RUN_RC self=$VM2LXC_SELF a ct="" started=0 line
  shift 2 || true
  for a in "$@"; do
    [[ $a == --start ]] && started=1
  done
  while (($#)); do
    if [[ $1 == --ctid && -n ${2:-} ]]; then ct=$2; fi
    shift
  done
  if ((rc == 0)); then
    case $cmd in
      convert)
        printf 'SUCCESS: VM %s was converted into container %s.\n\n' "$subject" "$ct"
        if ((started)); then
          printf 'The container is RUNNING. VM %s is stopped and will not start at boot.\n' "$subject"
        else
          printf 'The container is STOPPED. VM %s is stopped and will not start at boot.\n' "$subject"
        fi
        printf '\nWHAT TO DO NEXT\n'
        printf '  1. Look at it:        pct config %s\n' "$ct"
        if ((!started)); then printf '  2. Cut over (start):  pct start %s\n' "$ct"; fi
        printf '  3. Check it came up:  %s verify %s   (or: pct exec %s -- ip -br a)\n' "$self" "$ct" "$ct"
        printf '  4. Changed your mind: main menu > Undo > container %s\n' "$ct"
        printf '                        (destroys the container, starts VM %s again)\n' "$subject"
        printf '\nIMPORTANT\n'
        printf '  Never run VM %s and container %s at the same time: they share one MAC address.\n' "$subject" "$ct"
        printf '  What is written inside the container after today is lost by Undo.\n'
        if grep -q 'Tailscale state was copied' "$UI_TMP/run.log" 2>/dev/null; then
          printf '  Tailscale: the VM and the container are ONE node. Do not run both.\n'
        fi
        ;;
      undo)
        printf 'SUCCESS: container %s was destroyed and the conversion is undone.\n\n' "$subject"
        line=$(grep -E '^Undone\.' "$UI_TMP/run.log" 2>/dev/null | head -1 || true)
        if [[ -n $line ]]; then printf '%s\n\n' "$line"; fi
        local vm_hint="<vm id>"
        if [[ $line =~ VM[[:space:]]([0-9]+) ]]; then vm_hint=${BASH_REMATCH[1]}; fi
        printf 'WHAT TO DO NEXT\n'
        printf '  1. Check the VM:        qm status %s\n' "$vm_hint"
        printf '  2. Convert again:       main menu > Convert\n'
        printf '  3. Nothing is left over: %s cleanup   (lists only)\n' "$self"
        ;;
      inspect)
        printf 'SUCCESS: the disk of VM %s was looked at, and everything mounted for it was removed again.\n\n' "$subject"
        line=$(grep -E '^Guest verdict:' "$UI_TMP/run.log" 2>/dev/null | head -1 || true)
        if [[ -n $line ]]; then printf '%s\n\n' "$line"; fi
        printf 'WHAT TO DO NEXT\n'
        printf '  1. Read the [RED] and [YELLOW] lines in the log below.\n'
        printf '  2. No RED: main menu > Convert > VM %s\n' "$subject"
        printf '  3. RED: the VM cannot be converted as it is. The reason is in the log.\n'
        ;;
      cleanup)
        printf 'SUCCESS: the leftovers of unfinished runs were removed and their journals closed.\n\n'
        printf 'WHAT TO DO NEXT\n'
        printf '  Nothing. Go back to the main menu.\n'
        ;;
      *)
        printf 'SUCCESS: finished.\n'
        ;;
    esac
  else
    case $rc in
      130) printf 'CANCELLED (exit 130): you pressed Ctrl-C. The run was stopped and cleaned up.\n' ;;
      *) printf 'FAILED (exit %s): the %s did not complete.\n' "$rc" "$cmd" ;;
    esac
    printf '\nWHY\n'
    grep -E '^(vm2lxc:|  \[RED\])' "$UI_TMP/run.log" 2>/dev/null | tail -6 | sed 's/^/  /' || true
    printf '\nWHAT TO DO NEXT\n'
    printf '  1. Read the reason above; everything the program printed is in the log below.\n'
    if [[ $cmd == convert || $cmd == inspect ]]; then
      printf '  2. Your VM is restarted automatically if it was running. Check:  qm status %s\n' "$subject"
    fi
    printf '  3. See whether anything was left behind:  %s cleanup\n' "$self"
    printf '     (it only lists; add --yes to remove what it lists)\n'
    printf '  4. Fix the cause, then run it again from the main menu.\n'
    if [[ $cmd == convert ]]; then
      printf '\nThe VM'"'"'s own disks were never written, so it is unchanged.\n'
    fi
  fi
}

# menu_result <command> <subject> <args...>: the result screen (summary on top, the full log below) and the same text in
# the terminal's scrollback.
menu_result() {
  local rc=$UI_RUN_RC head
  if ((rc == 0)); then head="SUCCESS"; elif ((rc == 130)); then head="CANCELLED (exit 130)"; else head="FAILED (exit $rc)"; fi
  {
    menu_result_summary "$@"
    printf '\n------------------------------------------------------------------------\n'
    printf 'FULL LOG OF THIS RUN\n\n'
    cat -- "$UI_TMP/run.log"
  } >"$UI_TMP/result.txt"
  ui_text "$head" "$UI_TMP/result.txt"
  if [[ $UI_BACKEND == whiptail ]]; then
    printf '\n--- %s ---\n' "$head"
    cat -- "$UI_TMP/result.txt"
  fi
}

# menu_continue <action> <title> <args...>: check the arguments with a plan first, then run for real and show the
# result. rc 0 it ran, rc 1 the plan refused it (shown, nothing ran).
menu_continue() {
  local action=$1 title=$2
  shift 2
  menu_plan "$@"
  if ((MENU_RC != 0)); then
    ui_text "Cannot continue (exit $MENU_RC): nothing was changed" "$UI_TMP/plan.txt"
    return 1
  fi
  menu_execute "$action" "$title" "$@"
  menu_result "$@"
  return 0
}

# --- choosing things --------------------------------------------------------------------------------------------

# menu_pick_vm <title> <text>: the ranked VM list as a menu; the best candidate is the default. REPLY = the vmid.
menu_pick_vm() {
  local rank saved vmid name state verdict ram saved_txt disk why def=""
  local -a items=()
  scan_collect
  if ((${#SCAN_ROWS[@]} == 0)); then
    ui_msg "No VMs" "No VMs were found on node $PVE_NODE_NAME."
    return 1
  fi
  while IFS=$'\t' read -r rank saved vmid name state verdict ram saved_txt disk why; do
    items+=("$vmid" "$(printf '%-22.22s %-8s %-7s %-16s %s' "$name" "$state" "$verdict" "$ram" "$disk")")
    if [[ -z $def && $verdict != RED && $verdict != ERROR ]]; then def=$vmid; fi
  done < <(scan_sorted_rows)
  if [[ -z $def ]]; then def=${items[0]}; fi
  ui_menu "$1" "$2" "$def" "${items[@]}"
}

# menu_pick_ct [title] [prompt]: the conversions that can still be verified or undone. REPLY = the container id.
menu_pick_ct() {
  local title=${1:-"Undo: which container?"} prompt=${2:-"Undo destroys the container and starts its VM again."}
  local r first=""
  local -a items=()
  while IFS= read -r r; do
    journal_load "$r" 2>/dev/null || continue
    [[ -n $JL_CT ]] || continue
    items+=("$JL_CT" "container $JL_CT  from  VM $RUN_VMID   (run $r)")
    if [[ -z $first ]]; then first=$JL_CT; fi
  done < <(runs_committed)
  if [[ -z $first ]]; then
    ui_msg "Nothing to undo" "No finished conversion is waiting: there is no container made by vm2lxc that undo could remove."
    return 1
  fi
  ui_menu "$title" "$prompt" "$first" "${items[@]}"
}

# --- the review hubs: ONE screen with the plan, the settings, Continue, Back and Quit -------------------------------
# The first Enter on a hub shows the plan (changes nothing). Only after the plan was looked at does Continue become
# the highlighted default, and any edit makes the plan stale again.

# menu_hub_simple <action> <title> <consequence> <engine args...>: inspect, undo and cleanup have nothing to edit.
menu_hub_simple() {
  local action=$1 title=$2 consequence=$3 seen=0 def rc
  shift 3
  local -a args=("$@")
  while :; do
    def=plan
    if ((seen)); then def="continue"; fi
    rc=0
    ui_menu "$title" "The exact command Continue runs:  $(menu_cmdline "${MENU_GLOBALS[@]}" "${args[@]}" --yes)"$'\n'"Nothing runs until you pick Continue." "$def" \
      continue ">> Continue: $consequence" \
      plan "Show the full plan (changes nothing)" \
      back "Back" \
      quit "Quit (nothing is run)" || rc=$?
    case $rc in
      0) ;;
      2) return 2 ;;
      *) return 1 ;;
    esac
    case $REPLY in
      plan)
        menu_plan "${args[@]}"
        ui_text "Plan: $title" "$UI_TMP/plan.txt"
        seen=1
        ;;
      continue)
        if menu_continue "$action" "$title" "${args[@]}"; then return 0; fi
        ;;
      back) return 1 ;;
      quit)
        UI_QUIT=1
        return 2
        ;;
    esac
  done
}

menu_valid_ctid() { [[ $1 =~ $RE_CTID ]] && ! pve_id_in_use "$1"; }
menu_valid_hostname() { [[ $1 =~ $RE_CT_NAME ]]; }
menu_valid_memory() { [[ $1 =~ ^[0-9]{2,6}$ ]]; }
menu_valid_cores() { [[ $1 =~ ^[0-9]{1,3}$ ]]; }
menu_yn() { if (($1)); then printf yes; else printf no; fi; }

# menu_convert_hub <vmid>: rc 0 it ran, 1 back to the VM list, 2 quit
menu_convert_hub() {
  local vmid=$1 vname vstate seen=0 def rc field hctid hhost vmem vcores hmem hcores hsize=keep hpriv=0 hstart=0 stop_note="" sz_label=""
  local -a args
  vm_context_load "$vmid" 2>/dev/null || {
    ui_msg "Cannot read VM $vmid" "VM $vmid could not be read on node $PVE_NODE_NAME. Nothing was changed."
    return 1
  }
  sanitize_text "$(qmc_get name '(unnamed)')"
  vname=$REPLY
  hctid=$(pve_nextid 2>/dev/null) || hctid=""
  if [[ ! $hctid =~ $RE_CTID ]]; then
    ui_msg "No free container id" "Could not read a free container id from Proxmox (pvesh get /cluster/nextid failed). Nothing was changed."
    return 1
  fi
  hhost=$(conv_hostname "$(qmc_get name)" "$hctid")
  vmem=$(qmc_memory_mb)
  vcores=$(qmc_cores)
  hmem=$vmem
  hcores=$vcores
  sizing_collect "$vmid"
  sizing_judge "$vmem" "$vcores"
  vstate=$(vm_run_state "$vmid")
  if [[ $vstate == running ]]; then stop_note=", stopping the VM first"; fi
  while :; do
    args=(convert "$vmid" --ctid "$hctid" --hostname "$hhost" --memory "$hmem" --cores "$hcores")
    if ((hpriv)); then args+=(--privileged); fi
    if ((hstart)); then args+=(--start); fi
    if [[ ${SZ[mode]:-keep} == choices ]]; then
      sz_label="$hsize (rec ${SZ[mem_rec]}M/${SZ[cpu_rec]:-$vcores}c, ${SZ[confidence]^^})"
    else
      sz_label="$hsize (${SZ[confidence]^^}, <24h history)"
    fi
    def=plan
    if ((seen)); then def="continue"; fi
    rc=0
    ui_menu "Convert VM $vmid \"$vname\"" "The exact command Continue runs:  $(menu_cmdline "${MENU_GLOBALS[@]}" "${args[@]}" --yes)"$'\n'"Nothing runs until you pick Continue. Pick a setting to change it." "$def" \
      continue ">> Continue: build container $hctid from VM $vmid$stop_note" \
      plan "Show the full plan (changes nothing)" \
      ctid "$(printf '%-26s %s' 'Container id' "$hctid")" \
      hostname "$(printf '%-26s %s' 'Hostname' "$hhost")" \
      sizing "$(printf '%-26s %s' 'Sizing (RRD)' "$sz_label")" \
      memory "$(printf '%-26s %s' 'RAM (MB)' "$hmem")" \
      cores "$(printf '%-26s %s' 'Cores' "$hcores")" \
      privileged "$(printf '%-26s %s' 'Privileged container' "$(menu_yn "$hpriv")")" \
      start "$(printf '%-26s %s' 'Start it after creating' "$(menu_yn "$hstart")")" \
      back "Back to the VM list" \
      quit "Quit (nothing is run)" || rc=$?
    case $rc in
      0) ;;
      2) return 2 ;;
      *) return 1 ;;
    esac
    case $REPLY in
      plan)
        menu_plan "${args[@]}"
        ui_text "Plan: convert VM $vmid" "$UI_TMP/plan.txt"
        seen=1
        ;;
      continue)
        if menu_continue convert "Converting VM $vmid" "${args[@]}"; then return 0; fi
        ;;
      sizing)
        if [[ ${SZ[mode]:-keep} != choices ]]; then
          ui_msg "Sizing (RRD)" "RRD confidence is ${SZ[confidence]^^} (under 24h of history or unreadable): keeping the VM's current size (${vmem} MB RAM, ${vcores} cores). You can still edit RAM and Cores directly."
        else
          local rec_m=${SZ[mem_rec]} lean_m=${SZ[mem_lean]} rec_c=${SZ[cpu_rec]:-$vcores} lean_c=${SZ[cpu_lean]:-$vcores} rec_save lean_save sz_def
          rec_save=$((vmem - rec_m))
          lean_save=$((vmem - lean_m))
          sz_def=recommended
          if [[ $hsize == lean || $hsize == keep ]]; then sz_def=$hsize; fi
          rc=0
          ui_menu "Sizing preset (VM $vmid)" "RRD ${SZ[tf]} history, confidence ${SZ[confidence]^^} (p95 ${SZ[mem_p95]}M, max ${SZ[mem_max]}M). Pick a size:" "$sz_def" \
            recommended "Recommended: ${SZ[mem_rec]} MB RAM, ${rec_c} core(s)  (saves ${rec_save}M)" \
            lean "Lean:        ${SZ[mem_lean]} MB RAM, ${lean_c} core(s)  (saves ${lean_save}M)" \
            keep "Keep VM:     ${vmem} MB RAM, ${vcores} core(s)" || rc=$?
          if ((rc == 2)); then return 2; fi
          if ((rc == 0)); then
            case $REPLY in
              recommended) hmem=${SZ[mem_rec]} hcores=$rec_c hsize=recommended seen=0 ;;
              lean) hmem=${SZ[mem_lean]} hcores=$lean_c hsize=lean seen=0 ;;
              keep) hmem=$vmem hcores=$vcores hsize=keep seen=0 ;;
            esac
          fi
        fi
        ;;
      ctid | hostname | memory | cores)
        field=$REPLY # REPLY is overwritten by the input box: remember which setting this is
        rc=0
        case $field in
          ctid) ui_input "Container id" "The id of the NEW container: 100 or higher, not used by any VM or container." "$hctid" menu_valid_ctid "That id is not valid or is already used by a VM or a container." || rc=$? ;;
          hostname) ui_input "Hostname" "The container's hostname (lower-case letters, digits and '-')." "$hhost" menu_valid_hostname "Use lower-case letters, digits and '-', starting and ending with a letter or digit." || rc=$? ;;
          memory) ui_input "RAM" "Container RAM in MB (the VM has ${vmem})." "$hmem" menu_valid_memory "Give a whole number of MB (at least 10)." || rc=$? ;;
          cores) ui_input "Cores" "Container cores (the VM has ${vcores})." "$hcores" menu_valid_cores "Give a whole number." || rc=$? ;;
        esac
        if ((rc == 2)); then return 2; fi
        if ((rc == 0)); then
          case $field in
            ctid) hctid=$REPLY ;;
            hostname) hhost=$REPLY ;;
            memory) hmem=$REPLY hsize=custom ;;
            cores) hcores=$REPLY hsize=custom ;;
          esac
          seen=0 # any edit makes the plan stale: the next Enter shows it again
        fi
        ;;
      privileged)
        if ((hpriv)); then
          hpriv=0
          seen=0
        elif ui_yesno "Privileged container" "A privileged container is NOT isolated from the host the way an unprivileged one is. Only choose it if the guest cannot run unprivileged. Make it privileged?" no; then
          hpriv=1
          seen=0
        fi
        ;;
      start)
        if ((hstart)); then hstart=0; else hstart=1; fi
        seen=0
        ;;
      back) return 1 ;;
      quit)
        UI_QUIT=1
        return 2
        ;;
    esac
  done
}

# --- the actions ------------------------------------------------------------------------------------------------
# Every action returns 0 or 1 to go back to the main menu, or 2 when the person asked to leave.

# menu_look <title> <gauge action> <engine args...>: scan and preflight. Looking inside a disk takes a read-only snapshot of
# it (the engine behind Inspect), so it is a choice made here, with Esc/Back meaning nothing ran. rc 1 back, 2 quit.
menu_look() {
  local title=$1 gauge=$2 rc=0
  shift 2
  ui_menu "$title" "Look inside the disks too? It takes a read-only snapshot of each disk, mounts it read-only, runs the 12 guest checks and removes it again. No VM is changed. Without it only the VM configuration is read, so the verdict stays provisional." inside \
    inside ">> Look inside (a few seconds per VM)" \
    config "Config only (fast, provisional)" \
    back "Back" \
    quit "Quit (nothing is run)" || rc=$?
  case $rc in
    0) ;;
    2) return 2 ;;
    *) return 1 ;;
  esac
  case $REPLY in
    inside)
      ui_run "$gauge" "$title" "$UI_TMP/run.log" -- "${MENU_GLOBALS[@]}" "$@"
      case $UI_RUN_RC in
        0 | 10 | 20) # 10 and 20 are a preflight's YELLOW and RED verdicts, not failures
          ui_text "$title" "$UI_TMP/run.log"
          if [[ $UI_BACKEND == whiptail ]]; then cat -- "$UI_TMP/run.log"; fi
          ;;
        *) menu_result "$@" ;;
      esac
      ;;
    config)
      menu_plan "$@" --no-inspect
      ui_text "$title (config only)" "$UI_TMP/plan.txt"
      ;;
    back) return 1 ;;
    quit)
      UI_QUIT=1
      return 2
      ;;
  esac
  return 0
}
menu_do_scan() {
  menu_look "Scan: every VM, ranked" scan scan
}

menu_do_preflight() {
  local rc=0 vmid
  menu_pick_vm "Preflight: which VM?" "A read-only check of one VM: verdict, reasons, sizing." || rc=$?
  case $rc in
    0) ;;
    2) return 2 ;;
    *) return 1 ;;
  esac
  vmid=$REPLY
  menu_look "Preflight: VM $vmid" inspect preflight "$vmid"
}

menu_do_inspect() {
  local rc vmid
  while :; do
    rc=0
    menu_pick_vm "Inspect: which VM?" "Snapshots its disks, mounts them read-only, runs the guest checks, then removes it all again." || rc=$?
    case $rc in
      0) ;;
      2) return 2 ;;
      *) return 1 ;;
    esac
    vmid=$REPLY
    rc=0
    menu_hub_simple inspect "Inspect VM $vmid" "snapshot VM $vmid's disks, look inside read-only, tear it all down" inspect "$vmid" || rc=$?
    case $rc in
      0) return 0 ;;
      2) return 2 ;;
    esac
  done
}

menu_do_convert() {
  local rc vmid
  while :; do
    rc=0
    menu_pick_vm "Convert: which VM?" "The VM to turn into a NEW container. The best candidate is highlighted; the VM itself is kept." || rc=$?
    case $rc in
      0) ;;
      2) return 2 ;;
      *) return 1 ;;
    esac
    vmid=$REPLY
    rc=0
    menu_convert_hub "$vmid" || rc=$?
    case $rc in
      0) return 0 ;;
      2) return 2 ;;
    esac
  done
}

menu_do_undo() {
  local rc=0 ct
  menu_pick_ct || rc=$?
  case $rc in
    0) ;;
    2) return 2 ;;
    *) return 1 ;;
  esac
  ct=$REPLY
  rc=0
  menu_hub_simple undo "Undo container $ct" "destroy container $ct and start its VM again" undo "$ct" || rc=$?
  if ((rc == 2)); then return 2; fi
  return 0
}

menu_do_cleanup() {
  local rc=0
  menu_plan cleanup
  if grep -q 'Nothing to clean up' "$UI_TMP/plan.txt"; then
    ui_msg "Clean up" "Nothing to clean up: no unfinished vm2lxc run."
    return 0
  fi
  menu_hub_simple cleanup "Clean up" "remove what the unfinished runs left behind (only objects named in their journals)" cleanup || rc=$?
  if ((rc == 2)); then return 2; fi
  return 0
}

menu_do_status() {
  menu_plan status
  ui_text "Status: active conversions and soak" "$UI_TMP/plan.txt"
  return 0
}

menu_do_verify() {
  local rc=0 ct
  menu_pick_ct "Verify: which container?" "Read-only post-conversion audit: dual-run check, MAC/mounts, init and network." || rc=$?
  case $rc in
    0) ;;
    2) return 2 ;;
    *) return 1 ;;
  esac
  ct=$REPLY
  menu_plan verify "$ct"
  ui_text "Verify: container $ct" "$UI_TMP/plan.txt"
  return 0
}

menu_main() {
  local rc
  while :; do
    rc=0
    ui_menu "vm2lxc" "What do you want to do? Enter takes the highlighted default, Esc quits. Nothing changes anything until you confirm it on a review screen." scan \
      scan "Scan: rank every VM by how well it converts   (changes no VM)" \
      preflight "Preflight: check one VM   (changes no VM)" \
      inspect "Inspect: look inside one VM's disks, with a plan first" \
      convert "Convert a VM into a container" \
      undo "Undo a conversion: the container goes, the VM comes back" \
      cleanup "Clean up what a crashed run left behind" \
      verify "Verify a converted container (read-only health & dual-run check)" \
      status "Status: active conversions, soak window and unfinished runs" \
      quit "Quit" || rc=$?
    if ((rc != 0)); then return 0; fi
    case $REPLY in
      scan) menu_do_scan || true ;;
      preflight) menu_do_preflight || true ;;
      inspect) menu_do_inspect || true ;;
      convert) menu_do_convert || true ;;
      undo) menu_do_undo || true ;;
      cleanup) menu_do_cleanup || true ;;
      verify) menu_do_verify || true ;;
      status) menu_do_status || true ;;
      quit) return 0 ;;
    esac
    if ((UI_QUIT)); then return 0; fi
  done
}

# --- unattended: the same flow from an answers file (R33) -----------------------------------------------------------
# Nothing is prompted. It shows the plan, and it executes only when the file says continue=yes AND --yes is on the
# command line: the file alone can never turn execution on, and a key that does not belong to the action is an error
# (a typo like a misspelt ctid must not be silently ignored).
menu_answers() {
  local action=${ANSWERS[action]:-} k allowed=""
  local -a args=()
  [[ -n $action ]] || die "$EXIT_USAGE" "--answers: 'action' is required (scan, preflight, inspect, convert, verify, status, undo or cleanup)"
  case $action in
    scan | status) allowed=" action " ;;
    preflight) allowed=" action vm " ;;
    inspect) allowed=" action vm continue " ;;
    convert) allowed=" action vm ctid hostname memory cores size privileged start continue " ;;
    verify) allowed=" action ct " ;;
    undo) allowed=" action ct continue " ;;
    cleanup) allowed=" action continue " ;;
  esac
  for k in "${!ANSWERS[@]}"; do
    [[ $allowed == *" $k "* ]] || die "$EXIT_USAGE" "--answers: '$k' does not apply to action '$action'"
  done
  case $action in
    scan | status) args=("$action") ;;
    preflight | inspect | convert)
      [[ -n ${ANSWERS[vm]:-} ]] || die "$EXIT_USAGE" "--answers: action '$action' needs 'vm'"
      args=("$action" "${ANSWERS[vm]}")
      ;;
    verify | undo)
      [[ -n ${ANSWERS[ct]:-} ]] || die "$EXIT_USAGE" "--answers: action '$action' needs 'ct'"
      args=("$action" "${ANSWERS[ct]}")
      ;;
    cleanup) args=(cleanup) ;;
  esac
  if [[ $action == convert ]]; then
    if [[ -n ${ANSWERS[ctid]:-} ]]; then args+=(--ctid "${ANSWERS[ctid]}"); fi
    if [[ -n ${ANSWERS[hostname]:-} ]]; then args+=(--hostname "${ANSWERS[hostname]}"); fi
    if [[ -n ${ANSWERS[memory]:-} ]]; then args+=(--memory "${ANSWERS[memory]}"); fi
    if [[ -n ${ANSWERS[cores]:-} ]]; then args+=(--cores "${ANSWERS[cores]}"); fi
    if [[ -n ${ANSWERS[size]:-} ]]; then args+=(--size "${ANSWERS[size]}"); fi
    if [[ ${ANSWERS[privileged]:-no} == yes ]]; then args+=(--privileged); fi
    if [[ ${ANSWERS[start]:-no} == yes ]]; then args+=(--start); fi
  fi
  case $action in
    scan | preflight)
      # looking inside takes read-only snapshots: --yes on the command line is the consent, as for everything that executes
      if ((!OPT_YES)) || ((OPT_DRY_RUN)); then args+=(--no-inspect); fi
      ;;
  esac
  menu_plan "${args[@]}"
  cat -- "$UI_TMP/plan.txt"
  case $action in
    scan | preflight | status | verify) return "$MENU_RC" ;; # read-only commands return their own exit code
  esac
  if ((MENU_RC != 0)); then return "$MENU_RC"; fi # a refused plan stays refused
  if ((OPT_YES)) && ((!OPT_DRY_RUN)) && [[ ${ANSWERS[continue]:-no} == yes ]]; then
    printf '\nExecuting (continue=yes in the answers file, and --yes on the command line):\n'
    menu_execute "$action" "$action" "${args[@]}"
    cat -- "$UI_TMP/run.log"
    return "$UI_RUN_RC"
  fi
  printf '\nNothing was executed: an answers-file run changes things only with continue=yes in the file AND --yes on the command line.\n'
  return 0
}

cmd_menu() {
  (($# == 0)) || die "$EXIT_USAGE" "usage: vm2lxc menu [--no-tui] [--answers FILE] [--node NAME] [--yes]"
  ui_init
  host_context_load
  UI_BACKTITLE="vm2lxc $VM2LXC_VERSION | node $PVE_NODE_NAME | $(pve_mode_label)"
  menu_globals
  if [[ $UI_BACKEND == answers ]]; then
    menu_answers
  else
    menu_main
  fi
}
