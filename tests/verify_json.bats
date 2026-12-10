#!/usr/bin/env bats
# Machine-readable --json output (preflight, scan, status, verify), Decision D10 (`vm2lxc status` soak window),
# Decision D12 (`vm2lxc verify <ct>` post-conversion audit), and Rail R43 (`hc_pct_exec` read-only probe allowlist).

bats_require_minimum_version 1.5.0
load helpers

Z1=rpool/data/vm-100-disk-0
C0=rpool/data/vm2lxc-100-rtest01-scsi0
CD0=/dev/zvol/$C0
CT=900

setup() {
  setup_fake_host
}

go() { VM2LXC_TEST_EXEC=1 VM2LXC_RUN_ID=rtest01 run_fx "$@"; }

seed_vm100() {
  seed_zvol "$Z1"
  seed_lsblk_dev "$CD0" "$CD0" "$CD0-part1 ext4" "$CD0-part2 vfat"
  fake_rootfs_suffix "-part1"
  local d="$FAKE_STATE/guest/$(fake_enc "$CD0-part1")"
  mkdir -p "$d/etc/network" "$d/etc/cloud" "$d/etc/systemd/system" "$d/usr/bin" "$d/bin" "$d/home/u" "$d/var/lib"
  printf 'ID=debian\nPRETTY_NAME="Debian GNU/Linux 12 (bookworm)"\n' >"$d/etc/os-release"
  printf 'UUID=aaaa-1 / ext4 defaults 0 1\n' >"$d/etc/fstab"
  printf 'auto lo\niface lo inet loopback\nauto ens18\niface ens18 inet dhcp\n' >"$d/etc/network/interfaces"
  printf 'machine-id-0123\n' >"$d/etc/machine-id"
}

seed_vm101_two_disk() {
  seed_lv pve vm-101-disk-0
  seed_lv pve vm-101-disk-1
  seed_lsblk_backing /dev/pve/vm2lxc-101-rtest01-scsi0 "@LOOP@" "@LOOP@p1 ext4"
  seed_lsblk_backing /dev/pve/vm2lxc-101-rtest01-scsi1 "@LOOP@ ext4"
  fake_rootfs_suffix "p1"
  local d="$FAKE_STATE/guest/$(fake_enc /dev/loop0p1)"
  mkdir -p "$d/etc/network" "$d/etc/systemd/system" "$d/usr/bin" "$d/bin" "$d/var/lib"
  printf 'ID=debian\nPRETTY_NAME="Debian GNU/Linux 12 (bookworm)"\n' >"$d/etc/os-release"
  printf 'UUID=aaaa-1 / ext4 defaults 0 1\nUUID=dddd-4 /srv/data ext4 defaults 0 2\n' >"$d/etc/fstab"
  printf 'auto ens18\niface ens18 inet dhcp\n' >"$d/etc/network/interfaces"
  printf 'dddd-4' >"$FAKE_STATE/blkid/$(fake_enc /dev/loop1).UUID"
  mkdir -p "$FAKE_STATE/guest/$(fake_enc /dev/loop1)/db"
  printf 'ok\n' >"$FAKE_STATE/guest/$(fake_enc /dev/loop1)/db/f"
}

# --- --json on preflight and scan ------------------------------------------------------------------------------

@test "--json on preflight: valid JSON with verdict, findings, disks, nics, sizing, and exact verdict exit codes" {
  run_fx preflight 100 --json
  [ "$status" -eq 0 ]
  jq -e '.command == "preflight" and .vmid == 100 and .verdict == "green" and .fixture_mode == true' <<<"$output" >/dev/null
  jq -e '.sizing.confidence == "high" and .sizing.mem_recommended_mb == 1024 and .sizing.mem_saved_mb == 3072' <<<"$output" >/dev/null
  jq -e 'any(.disks[]; .key == "scsi0" and .boot == true) and .nics[0].mac == "BC:24:11:AA:BB:64"' <<<"$output" >/dev/null
  run_fx preflight 102 --json
  [ "$status" -eq 10 ]
  jq -e '.verdict == "yellow" and .counts.yellow >= 1' <<<"$output" >/dev/null
  run_fx preflight 103 --json
  [ "$status" -eq 20 ]
  jq -e '.verdict == "red" and .counts.red >= 1' <<<"$output" >/dev/null
}

@test "--json on preflight with disk inspection: stdout is pure JSON (progress stays on stderr) and guest facts populate" {
  seed_vm100
  VM2LXC_TEST_EXEC=1 VM2LXC_RUN_ID=rtest01 VM2LXC_FIXTURE_DIR="$FIXTURES/pve8" run --separate-stderr "$VM2LXC" preflight 100 --json
  [ "$status" -eq 10 ] || { echo "status=$status out=$output err=$stderr"; return 1; } # yellow: cloud-init dir present
  jq -e '.inspected == true and .guest.os_id == "debian" and .guest.ostype == "debian" and (.guest.ran | length) == 12' <<<"$output" >/dev/null
  assert_nothing_left
}

@test "--json on scan: valid ranked JSON with totals and RAM saved" {
  run_fx scan --json
  [ "$status" -eq 0 ]
  jq -e '.command == "scan" and .counts.total == 12 and .counts.green == 5 and .counts.yellow == 2 and .counts.red == 5' <<<"$output" >/dev/null
  jq -e '.ram_saved_mb == 11392 and .vms[0].vmid == 101 and .vms[0].rank == 1 and .vms[0].saved_mb == 4480' <<<"$output" >/dev/null
}

@test "--json is refused (64) on commands that do not support it, and --soak-days only works on status" {
  run_fx convert 100 --json
  [ "$status" -eq 64 ]
  [[ $output == *"--json only works with preflight, scan, status and verify"* ]]
  run_fx undo 900 --json
  [ "$status" -eq 64 ]
  run_fx scan --soak-days 7
  [ "$status" -eq 64 ]
  [[ $output == *"--soak-days only works with 'vm2lxc status'"* ]]
  run_fx status --soak-days abc
  [ "$status" -eq 64 ]
}

# --- Decision D10: vm2lxc status & soak window -----------------------------------------------------------------

@test "status: empty state dir shows idle lock, no conversions, no unfinished runs (human and JSON)" {
  run_fx status
  [ "$status" -eq 0 ]
  [[ $output == *"Lock: idle"* && $output == *"Active conversions"* && $output == *"(none)"* ]]
  run_fx status --json
  [ "$status" -eq 0 ]
  jq -e '.command == "status" and .lock_held == false and .soak_days == 7 and (.conversions | length) == 0 and (.unfinished_runs | length) == 0' <<<"$output" >/dev/null
}

@test "status (D10): tracks soak age — soaking under 7 days, SOAK COMPLETE once past soak window, and shows unfinished runs" {
  seed_vm100
  go convert 100 --ctid "$CT" --yes
  [ "$status" -eq 0 ]
  local ep
  ep=$(awk -F'\t' '$1 == "RUN" { print $4 }' "$VM2LXC_STATE_DIR/runs/rtest01/journal")
  # 2 days later -> soaking
  VM2LXC_NOW=$((ep + 2 * 86400 + 3600)) go status --soak-days 7
  [ "$status" -eq 0 ]
  [[ $output == *"900"* && $output == *"100"* && $output == *"soaking (2d / 7d)"* ]]
  # 9 days later -> SOAK COMPLETE
  VM2LXC_NOW=$((ep + 9 * 86400)) go status --soak-days 7
  [ "$status" -eq 0 ]
  [[ $output == *"SOAK COMPLETE (>= 7d)"* && $output == *"vm2lxc undo 900 --yes"* ]]
  # JSON reflects soak_state cleanly
  VM2LXC_NOW=$((ep + 9 * 86400)) go status --soak-days 7 --json
  [ "$status" -eq 0 ]
  jq -e '.conversions[0].ctid == 900 and .conversions[0].vmid == 100 and .conversions[0].soak_state == "complete" and .conversions[0].age_days == 9' <<<"$output" >/dev/null
  # an unfinished crashed run is listed separately with cleanup hint
  mkdir -p "$VM2LXC_STATE_DIR/runs/rcrash01"
  printf '# vm2lxc journal v1\nRUN\trcrash01\t102\t%s\nSTEP\t1\tzfs-snapshot\ts\td\nST\t1\tDONE\n' "$ep" >"$VM2LXC_STATE_DIR/runs/rcrash01/journal"
  VM2LXC_NOW=$((ep + 60)) go status
  [[ $output == *"[OPEN] run rcrash01 (VM 102): 1 step(s) left -> run: vm2lxc cleanup --yes"* ]]
}

# --- Decision D12 & Rail R43: vm2lxc verify <ct> ---------------------------------------------------------------

@test "verify: unknown or unconverted container is exit 66; bad arguments are exit 64" {
  go verify
  [ "$status" -eq 64 ]
  go verify abc
  [ "$status" -eq 64 ]
  go verify 999
  [ "$status" -eq 66 ]
  [[ $output == *"no open vm2lxc conversion created container 999"* ]]
}

@test "verify (D12): a converted, running container with VM stopped passes every check (exit 0) in human and JSON modes" {
  seed_vm100
  go convert 100 --ctid "$CT" --yes --start
  [ "$status" -eq 0 ]
  go verify "$CT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ $output == *"VERDICT: PASS"* ]]
  [[ $output == *"[PASS] ct-tag"* && $output == *"[PASS] dual-run"* && $output == *"[PASS] mac-parity"* ]]
  [[ $output == *"[PASS] runtime-init"* && $output == *"[PASS] runtime-net"* && $output == *"[PASS] runtime-route"* && $output == *"[PASS] runtime-mounts"* ]]
  [[ $output == *"Nothing was changed: verify is read-only."* ]]
  go verify "$CT" --json
  [ "$status" -eq 0 ]
  jq -e '.command == "verify" and .ctid == 900 and .vmid == 100 and .verdict == "pass" and .counts.fail == 0 and .counts.warn == 0' <<<"$output" >/dev/null
}

@test "verify (D12): a stopped container warns (exit 10) and tells you how to cut over and re-verify" {
  seed_vm100
  go convert 100 --ctid "$CT" --yes
  [ "$status" -eq 0 ]
  go verify "$CT"
  [ "$status" -eq 10 ] || { echo "status=$status $output"; return 1; }
  [[ $output == *"VERDICT: WARN"* && $output == *"container 900 is stopped"* && $output == *"pct start 900"* ]]
}

@test "verify (D12): CRITICAL dual-run conflict (BOTH container and source VM running) is FAIL (exit 20)" {
  seed_vm100
  go convert 100 --ctid "$CT" --yes --start
  [ "$status" -eq 0 ]
  echo running >"$FAKE_STATE/vm/100.state" # simulate someone manually starting the VM while CT runs!
  go verify "$CT"
  [ "$status" -eq 20 ] || { echo "status=$status $output"; return 1; }
  [[ $output == *"VERDICT: FAIL"* && $output == *"CRITICAL: BOTH container 900 AND source VM 100 are RUNNING"* ]]
}

@test "verify (D12): detects missing ownership tag, degraded systemd, missing extra mount, and missing /dev/net/tun" {
  seed_vm101_two_disk
  local d="$FAKE_STATE/guest/$(fake_enc /dev/loop0p1)"
  mkdir -p "$d/var/lib/tailscale"
  printf '{"k":1}' >"$d/var/lib/tailscale/tailscaled.state"
  go convert 101 --ctid "$CT" --yes --start
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  # happy path with extra disk + Tailscale /dev/net/tun
  go verify "$CT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ $output == *"[PASS] runtime-mounts"* && $output == *"1 extra mount point"* && $output == *"[PASS] runtime-tun"* ]]

  # now inject degraded systemd -> WARN (10)
  printf 'degraded\n' >"$FAKE_STATE/ct/$CT/exec.systemd-state"
  printf 'foo.service loaded failed failed Foo\n' >"$FAKE_STATE/ct/$CT/exec.systemd-failed"
  go verify "$CT"
  [ "$status" -eq 10 ]
  [[ $output == *"systemd state: degraded (failed units: foo.service)"* ]]

  # now drop /srv/data from df AND drop /dev/net/tun -> FAIL (20)
  printf 'Filesystem Size Used Avail Use%% Mounted on\n/dev/root 20G 1G 19G 5%% /\n' >"$FAKE_STATE/ct/$CT/exec.df"
  : >"$FAKE_STATE/ct/$CT/exec.no-tun"
  go verify "$CT"
  [ "$status" -eq 20 ]
  [[ $output == *"expected extra volume mount point '/srv/data' is NOT mounted"* ]]
  [[ $output == *"/dev/net/tun is configured on container 900 but missing inside it"* ]]

  # now strip ownership tag -> ct-tag FAIL
  sed -i '/^tags:/d' "$FAKE_STATE/ct/$CT/conf"
  go verify "$CT"
  [ "$status" -eq 20 ]
  [[ $output == *"does NOT carry ownership tag vm2lxc-rtest01"* ]]
}

@test "verify (D12): Alpine OpenRC guest without systemd is detected cleanly" {
  seed_vm100
  go convert 100 --ctid "$CT" --yes --start
  [ "$status" -eq 0 ]
  printf 'unknown\n' >"$FAKE_STATE/ct/$CT/exec.systemd-state"
  printf ' networking [ started ]\n' >"$FAKE_STATE/ct/$CT/exec.openrc-status"
  go verify "$CT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ $output == *"OpenRC init responded"* ]]
}

@test "allowlist pct exec (Rail R43): only the 9 exact read-only probes on OUR container, zero arbitrary commands" {
  RUN_ID=rtest01 RUN_VMID=100 CT_ID=900
  run hc_pct exec 900 -- systemctl is-system-running
  [ "$status" -eq 0 ]
  run hc_pct exec 900 -- ip -br addr show
  [ "$status" -eq 0 ]
  run hc_pct exec 900 -- df -hP
  [ "$status" -eq 0 ]
  run hc_pct exec 900 -- test -c /dev/net/tun
  [ "$status" -eq 0 ]
  # wrong container id, missing --, extra args, shell escape, mutating commands all refused (77)
  local bad_rc
  for bad in \
    "exec 901 -- df -hP" \
    "exec 900 df -hP" \
    "exec 900 -- sh -c id" \
    "exec 900 -- bash" \
    "exec 900 -- systemctl stop ssh" \
    "exec 900 -- systemctl is-system-running --extra" \
    "exec 900 -- rm -rf /" \
    "exec 900 -- cat /etc/shadow" \
    "exec 900 -- test -c /dev/sda"; do
    bad_rc=0
    # shellcheck disable=SC2086
    hc_pct $bad 2>/dev/null || bad_rc=$?
    [ "$bad_rc" -eq 77 ] || { echo "expected 77 for 'pct $bad', got $bad_rc"; return 1; }
  done
}

@test "menu answers mode: status and verify actions work read-only and reject invalid keys" {
  seed_vm100
  go convert 100 --ctid "$CT" --yes --start
  [ "$status" -eq 0 ]
  local f=$BATS_TEST_TMPDIR/ans
  printf 'action=status\n' >"$f" && chmod 600 "$f"
  go menu --answers "$f"
  [ "$status" -eq 0 ]
  [[ $output == *"Active conversions"* && $output == *"900"* ]]
  printf 'action=verify\nct=900\n' >"$f" && chmod 600 "$f"
  go menu --answers "$f"
  [ "$status" -eq 0 ]
  [[ $output == *"VERDICT: PASS"* ]]
  printf 'action=verify\nct=900\ncontinue=yes\n' >"$f" && chmod 600 "$f"
  go menu --answers "$f"
  [ "$status" -eq 64 ]
}
