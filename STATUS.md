# vm2lxc status

Updated 2026-12-12 (Larry:Prime). Local repo `main`; remotes `forgejo` (private), `nas`, and `origin` = GitHub (**public** since 2026-11-17).
Front page: `README.md`. Designs: `docs/snapshot-layer.html` (rails R1-R21, R40), `docs/convert.html` (rails R22-R29, R39, R41-R43), `docs/menu.html` (rails R30-R38).

## TL;DR

- **Everything in the core and D7/D8/D10/D12 scope now exists and works**: `preflight`, `scan`, `inspect`, `cleanup`, the 12 guest checks, `convert`, `verify`, `status`, `undo`, `menu`, and `--json` output. There are no stubs left.
- **2026-12-10 uplift pass (version `0.2.0-alpha`, commits `2020147`..`fee18ea`)**:
  - Landed the R35 `ui_spawn` signal fix (resetting inherited `SIG_IGN` via `perl`/`python3` so Ctrl-C reaches menu-launched runs) and strengthened its test after mutation testing exposed that the original test passed vacuously.
  - Fixed 8 audit bugs & security edges: rejected leading-zero VMIDs in `vmid_valid` (prevents `jq --argjson` crash); fixed double-counted pending findings (24 instead of 12) in `preflight` when no Linux root is found + post-lock revalidation in `inspect_overlay`; eliminated unquoted glob expansion on guest `/etc/fstab` and `/etc/modules-load.d`; added Arch Linux `pacman` DB, BSD/appliance RED in `/etc/os-release`, `/etc/exports.d/*.exports`, binary fallbacks (`containerd`, `rpc.nfsd`, `snapd`, `libvirtd`, `qemu-system-x86_64`); fixed single-quoted Ubuntu/Subiquity netplan fix-ups, skipped backing up untouched netplan files, masked `qemu-guest-agent.service`, added multi-interface ifupdown + NetworkManager + RHEL `ifcfg` NIC detection; aligned `host_cmd` outer timeout with `qm`/`pct shutdown --timeout N`; fixed literal `<vm id>` in undo result screen and RAM prompt label in `menu_convert_hub`.
  - **Tailscale `/dev/net/tun` auto-passthrough (Rail R41, D3)**: automatically maps `--devN /dev/net/tun` when Tailscale is detected (sharing `devN` slots cleanly with USB devices), warns loudly if missing on host. Fake host only.
  - **Staging free-space guard (Rail R42)**: checks mounted guest usage vs available space under `/var/tmp/vm2lxc` (used + 10% + 128 MiB reserve) BEFORE writing a byte of archive. Fake host only.
  - **RRD sizing choices (Decision D8)**: `--size keep|recommended|lean` on `convert`, `size=` in `--answers`, and one-screen `Sizing (RRD)` preset in `menu_convert_hub` (<24h keeps VM size). Fake host only.
  - **Machine-readable `--json`**, **soak-period dashboard (`vm2lxc status [--soak-days N]`, D10)**, and **post-conversion audit (`vm2lxc verify <ct>`, D12 / Rail R43)** with critical dual-run conflict detection and exact-argv allowlisted read-only `pct exec` probes. Fake host only.
- **2026-12-12 Grok Build review & hardening pass (commit `130e032` + follow-up)**:
  - Triaged 10 findings from Grok Build (`grok-4.7-build-fast`): 7 Adopted, 2 Adapted, 1 Rejected (false positive on `[[ -L ... ]]`).
  - Fixed all 9 real defects: refuse duplicate conversion of a VM with an open journal + cross-run `act_undo_vm_stop` guard; `umask 077` on staging dirs (`0700`), `rootfs.tar` (`0600`), and mount dirs; removed dead `tailscale` probe from `hc_pct_exec`/`ct_probe`; extended `SED_FSTAB_EXPR` to comment out network/shared mounts (`nfs`, `cifs`, `virtiofs`, `_netdev`); added `PARTUUID`/`PARTLABEL` + `/boot/` normalization to `conv_fstab_mountpoint`; filtered virtual/VLAN NICs in `conv_guest_ifnames`; added `norecovery` to `btrfs` read-only mounts; made `conv_check_stage_space` fail closed; fixed tag globbing in `conv_tags_and_desc`.
  - Shipped two safety features: **soak NIC isolation (`vm-link`)** holds source VM NICs `link_down=1` during soak (restored on `undo`, checked in `verify`); **guest-agent `fsfreeze`/`fsthaw`** wraps live `inspect` snapshots when `qemu-guest-agent` answers `ping` (always thawed on error/signal, quiet fallback when absent). Fake host only.
- **548 tests pass, 0 failed, 1 skipped** (no `strace` on dev host; 0 skipped where installed), `shellcheck` clean.
- **Run for real** on a Proxmox VE 9.2.28 host (LVM-thin, 2026-11-17) against the four disposable test VMs 600-603, each converted into a container and undone again: Debian 12 cloud image, a two-disk Debian, Alpine, Ubuntu 24.04 with Tailscale.
- **ZFS and the 2026-11-18 / 2026-12-10 features (R39-R43, D7/D8/D10/D12, `--json`) have NOT yet run on real hardware**: fake/unit tested only.
- Grok 4.7 produced no review in four attempts (below); an independent fresh-context box review replaced it.

## What exists

| Command | State | Notes |
|---|---|---|
| `menu` (or bare `vm2lxc`) | built, fakes only | D7/D8 front-end with `Sizing (RRD)` preset, `Verify`, `Status`, result screen, R35 `ui_spawn`; **not yet driven by a person on a real host** |
| `preflight <vmid>` | config part real-host verified; R40 look-inside & `--json` fake only | verdict (exit 0/10/20), disk and NIC plan, RAM/CPU sizing from RRD, 12 guest checks |
| `scan [vmid...]` | config part real-host verified; R40 look-inside & `--json` fake only | ranks by verdict then RAM saved; ids restrict it; looks inside each non-RED VM |
| `inspect <vmid>` | real-host verified (LVM-thin) | plan; `--yes` snapshots, mounts read-only, runs the 12 guest checks, tears down |
| `cleanup` | real-host verified | lists, and with `--yes` removes, what a crashed run left; does not mistake a committed conversion for a crash |
| `convert <vmid>` | core real-host verified (LVM-thin, 4 guest types); R39/R41/R42/D8 fake only | stop-and-copy; unprivileged container; VM's MAC; extra disks as mount points; `--size`; `--start` for cutover |
| `verify <ct>` | built, fakes only | read-only post-conversion audit (D12/R43): tag, dual-run conflict guard, `onboot`, MAC parity, init/net/mounts/TUN; exit 0/10/20; `--json` |
| `status` | built, fakes only | read-only dashboard (D10): active undoable conversions + soak progress (`--soak-days N`), unfinished runs, lock state; `--json` |
| `undo <ct>` | real-host verified | destroys the container (only with its run tag), starts the VM if it was running; never while the container runs |

## Real-host evidence (2026-11-17, hex, PVE 9.2.28, test VMs 600-603 only)

- **Debian 12 cloud image (VM 600 -> CT 610):** 14-20 s. The source disk's sha256 was identical before and after. The
  container booted fully (`running`, no failed units), `eth0` UP with a DHCP address under the VM's MAC, gateway and
  DNS reachable. `undo` restarted the VM (it was running before).
- **Debian 12, two disks (VM 603 -> CT 613):** the second disk became `mp0` at `/home` (path read from the guest's
  fstab) as a separate ext4 volume; every file is sha256-identical to the source disk; network up.
- **Alpine 3.24 (VM 602 -> CT 612):** booted on OpenRC, services started, DHCP address, gateway reachable.
- **Ubuntu 24.04 with Tailscale (VM 601 -> CT 611):** converted but **not started** (a second copy of the node must
  not come online). Config, the copied Tailscale state, the netplan change and the fix-ups were checked inside the
  stopped container; `undo` restarted the VM.
- A first conversion of VM 600 with the VM already stopped checked that the source disk is bit-identical, and a real
  `undo` of a container that had been started by hand worked.
- **Three bugs only the real host showed**, all fixed with regression tests and mutation checks:
  1. netplan written by cloud-init matches the NIC by `PermanentMACAddress`; a veth has none, so `networkd` left it
     "unmanaged" and the NIC stayed DOWN (fix: remove exactly that shape in the copy, keep a backup);
  2. copying the second disk failed on `lost+found`: the new volume's own one is owned by real root (fix: exclude the
     source's; the failure itself rolled back perfectly);
  3. Ubuntu 24.04 was refused as "iSCSI/multipath configured": the cloud image ships the packages and a stock
     `multipath.conf` (fix: RED only for real use; refused twice before the check was tight enough).
- Earlier (read-only engine): 61 injected `SIGKILL`/`SIGTERM`/`SIGHUP` runs recovered; a real PBS backup job locking the
  test VMs led to rail R15; an independent review found 12 issues, all fixed (R16-R21).

## What is NOT proven

- **ZFS**, including the kernel-name `/dev/zdN` handling, has only run against the fake.
- **Proxmox VE 8.x**, qcow2/dir/Ceph storage, **privileged containers**, XFS/btrfs guests, distros other than Debian,
  Ubuntu and Alpine: not run.
- **DHCP guests keep their MAC, not necessarily their IP.** VM 600's container got `10.0.0.228` while the VM has
  `.227`. The address is the DHCP server's decision (a reservation by MAC pins it).
- **Tailscale:** state is copied and the output warns, but `undo` does not copy state back into the VM.
- The container keeps the guest's kernel and initramfs packages (unused). Staging needs free space in `/var/tmp`
  about the size of the guest. One filesystem per extra disk. Everything written in the container after the
  conversion is lost by `undo`.
- **The look inside (R40) and the result screen have only run against the fake host and the scripted whiptail**; the real hex
  menu, a scan across many VMs with real LVM/ZFS, and its time per VM are unproven.
- **USB mapping (R39) has only run against the fake host.** No real USB device has been mapped into a real container; the
  sysfs reader was run read-only on hex and parsed its four real devices. Bus/device numbers change on replug; a serial
  port keeps the host's name inside the container.
- **The menu has only run against fakes** (a scripted whiptail, a fake host). The real whiptail in a real terminal, the
  terminal-size fallback and the look of the screens are unverified.
- Not built: `--live` two-pass copy (D2), the verified vzdump backup (D9), Tailscale state hand-back on `undo`. (D8 sizing choices, D10 soak tracking, and D12 post-conversion `verify` are now built and tested against fakes.)

## Look inside by default (R40) and the result screen

Fred, 2026-11-18, shown the hex menu: preflight said "12 guest-internal checks still need disk inspection (not implemented yet)",
and after a real conversion the menu "puts me back" at the main menu with no success screen. I recommended an opt-in
`--inspect`; **Fred chose "Always inspect"** and that is what was built, against that advice, so it is recorded here.
Code: `inspect_overlay` (+ `_wanted`, `_teardown`) in `lib/inspect.sh`, called by `scan_one` and `cmd_preflight`;
`--no-inspect`; honest "not checked, <reason>" wording; `menu_look`, `menu_result_summary`, `menu_result` in `lib/menu.sh`.
Rail R40 in `docs/snapshot-layer.html`; the screens in `docs/menu.html`. Tests: 29 more (`tests/overlay.bats`, the menu, the
readonly guard); 17 reversals, all caught (two survived at first: a RED VM that could not be planned, and a first look that
failed while a later VM hid the leftover; both tests were strengthened). **Real hex run still to do**: Fred runs the menu.
The old static/dynamic "scan only reads" guards now pass `--no-inspect`, and one new dynamic test proves a scan with stubbed
(untrusted) tools refuses, changes nothing and exits 77.

## USB passthrough (R39)

Fred, 2026-11-18: "add USB mapping to the system". Code: `lib/usbmap.sh` (find and resolve), `usb_parse_spec` in
`lib/qmconf.sh`, `pve_usb_inventory` in `lib/pve.sh` (reads sysfs, fixture file `usb-devices.txt`), `conv_decide` and
`conv_print_usb` in `lib/convert.sh`, `RE_CT_DEV` in `lib/hostexec.sh` (`--devN` accepts only `/dev/bus/usb/BBB/DDD` and
`/dev/ttyUSBn|ttyACMn`, no options). Looked up after the VM stops, because QEMU holds the device while it runs. Exactly one
match maps; none, two identical, `mapping=` or unknown map nothing and are reported in the plan, the notes and the summary.
Tests: 29 new (`tests/usbmap.bats`, USB cases in `convert.bats`, `checks.bats`, `hostexec.bats`); 15 reversals, all caught.
Read from hex's own PVE 9.2.28 code: a dev entry is owned by the container's root, mode 0660, mapped for unprivileged.

## The menu (D7)

Fred, 2026-11-17: "I thought we talked about a script with a menu system": D7 in `docs/BRIEF.md`, never built until now.
Design and the nine rails (R30-R38): `docs/menu.html`. The one idea: **the menu is only a front-end.** It re-runs this
same program with the flags you could type, shows that exact command first, and executes only after an explicit Continue
(or, unattended, `continue=yes` in the answers file **and** `--yes`). Esc, Back, Quit, the end of input and a refused
plan all end in "nothing ran". The first Enter on a review screen shows the plan; Continue becomes the default only after.

- **Code:** `lib/ui.sh` (backends, answers parser, progress), `lib/menu.sh` (the flows), small hooks in the engine
  (`progress_emit` in `run_apply`, `run_teardown` and the guest-check gate; `scan_collect` split out of `cmd_scan`),
  `scratch_new`/`scratch_free` and `runs_committed` in `lib/hostexec.sh`.
- **Tests: 78 new** (`tests/ui.bats`, `tests/menu.bats`, a scripted `tests/stubs/whiptail.sh`), plus two older tests
  changed on purpose (`--answers` is now refused outside `menu`, rail R33).
- **Mutation check of the menu's rails: 43 reversals, all caught.** Three survived at first and each exposed a weak test
  (the menu claiming to execute under `--dry-run`; an id already used by a VM; a second run's progress bar ending at
  once), all strengthened. Every mutant was syntax-checked, so a "kill" is an assertion failing, not a parse error.
- **Found while building it:** undo's progress counted journal positions and would have jumped from 25% to 91% (fixed:
  steps are counted by what is done); the static guard that only `hostexec.sh` may `rm` was right, so the scratch-dir
  cleanup lives there behind audited helpers instead of the guard being loosened; a second Ctrl-C during the engine's
  teardown cuts that step short (existing behaviour: `timeout --foreground` forwards the signal), the teardown stops as
  INCOMPLETE, the menu reports it, and `vm2lxc cleanup --yes` finishes it (tested end to end).
- **Not proven:** the real whiptail in a real terminal; the 72x18 size fallback and `TERM=dumb` (read from a terminal
  the tests do not have). Ctrl-C is tested with the scripted whiptail and a signal to the process group.
- **On hex:** the menu source (commit `b393916`) was copied to `/root/vm2lxc-src` on 2026-11-17 at Fred's word and checked:
  per-file and combined sha256 identical to the committed tree, every file parses, `--help` lists `menu`, `--answers`
  and `--no-tui`. Nothing was run on hex; the host was idle (no vm2lxc process, no open run). hex has no git, so a later
  update is the same copy: `cd ~/nas/Projects/vm2lxc.proxmox && scp -r vm2lxc lib hex:/root/vm2lxc-src/`.
  To try it: `ssh hex`, `cd /root/vm2lxc-src && ./vm2lxc`. Test VMs 600-603 only.

## Grok 4.7: four attempts, zero findings

1. Plan mode, 22 min: died on a compound shell command not covered by my `--allow` rules (headless cannot ask).
2. 45 min in a bwrap + strict sandbox: killed by my cap, 30 tool calls, nothing written.
3. 40 min, focused brief, `--effort medium`: killed by the cap, 17 tool calls, nothing written.
4. 8 min, 13 KB inline, `--effort low`: timed out, 0 bytes.

Measured from Grok's own event log: 99-100% of every session was `streaming_reasoning`, tool execution about 0 seconds,
and `--effort` made no measurable difference. So it is the model deliberating without converging, not the sandbox.

## Open questions

1. **GitHub visibility: public, as chosen by Fred on 2026-11-17, against the advice to scrub first.** The full history is public,
   including the internal planning notes (`docs/BRIEF.md`, `docs/KICKOFF.md`) that name internal bots and the VM ids the
   tool is told never to touch (110, 111, 120, 121, 301, 351), private-range LAN addresses, and an ssh alias. A survey
   of all 23 commits found no secrets, no tailnet name and no email addresses (gitleaks clean). Forgejo stays private
   (the server enforces it). If Fred later wants the notes gone from history, that means a fresh public repo.
2. **jq on PVE 8.** PVE 9.2 ships jq 1.7 (fine). PVE 8 ships 1.6; the code sticks to 1.6 features but only 1.7 has run.
3. **A real ZFS run** needs a PVE host with a ZFS-backed VM.

## Left on the test host (hex)

`/root/vm2lxc-src` (the deployed source: the menu version, `b393916`, copied and checksum-verified 2026-11-17) and `/var/lib/vm2lxc/runs/*` (78 small CLOSED/COMMITTED journals, the audit
trail of the real runs). Both are mine and safe to remove, and both are deliberately kept.
The three scratch files I had left (`/root/vm600-disk0.sha.before`, `/root/mountwatch.log`, `/root/sweep.out`) were
deleted on 2026-11-17 at Fred's word, after checking nothing had them open; `vm2lxc cleanup` on hex then reported no
unfinished run. The four test VMs are running; no test containers (610-613) exist.

## Publishing

`forgejo` = `ssh://for-nixfred/nixfred/vm2lxc.proxmox.git` (private on the server), `nas` =
`ssh://pi@10.0.0.9/srv/git/vm2lxc.proxmox.git`, `origin` = `https://github.com/nixfred/vm2lxc.git` (public, MIT detected by GitHub).
