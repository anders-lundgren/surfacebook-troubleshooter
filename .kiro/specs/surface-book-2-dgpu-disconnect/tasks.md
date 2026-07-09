# Implementation Plan: Surface Book 2 dGPU Disconnect Diagnostic Runbook

## Overview

This plan executes the hypothesis-driven diagnostic and remediation runbook defined in
`design.md`. It is **not** a software project — it is an ordered set of diagnostic and
remediation **actions** the User (a software engineer, not a Windows-internals
specialist) performs on a Surface Book 2 whose NVIDIA GTX 1060 dGPU disconnects within
seconds of launching Blender 2.93 on Windows 11, while the dual-boot Windows 10
partition runs the same workload cleanly.

The task order is the **master step table** from `design.md`, and it is strictly
**reversible-first**: every observational/reversible step (Phases 0–3 and the reversible
arm of Phase 4) is completed before the **RISK BOUNDARY**. No task past the boundary may
run until a verified dual-boot `Recovery_Point` exists.

A critical constraint shapes this plan: **no external or full data backup is available**
(no backup solution is on hand, and both disk partitions sit at ~90% occupancy). Recovery
therefore does **not** rest on a backup. It rests on the machine's **dual-boot layout**:
the partition that is not the target of a risky step (the `Other_Partition`) stays
independently bootable and data-accessible and is the safety net — only one partition
must survive to retain data access. A valid `Recovery_Point` is (a) the Other_Partition
bootable + data-accessible (mandatory), (b) a best-effort Windows System Restore point on
the affected partition **where free disk space permits** (not mandatory), and
(c) a documented per-step reversal (mandatory). Any action that could compromise **both**
partitions at once — UEFI/firmware flashing, whole-disk operations, partition-table
changes, and shared boot manager / EFI System Partition edits — is a **Forbidden_Action**
and appears **nowhere** in this plan.

The one scripted artifact is the PowerShell reproduction harness; all other tasks capture
evidence with built-in Windows tooling only (no third-party software). Because this
repository is **intentionally public**, raw evidence stays outside the repo working copy
by default, anything committed is sanitized of PII, and no credentials/secrets are ever
committed.

Phase map:
- **Phase 0** — Establish and verify the dual-boot recovery invariant (no data backup).
- **Phase 1** — Build the Blender 2.93 reproduction harness.
- **Phase 2** — Single Windows 11 evidence-capture pass (with evidence-hygiene setup).
- **Phase 3** — Windows 10 known-good baseline diff.
- **Phase 4** — Run the discriminator, then per-hypothesis H1–H5 tests + remediations,
  including the conclusive TDR-delay A/B measurement (Condition A reversible, Condition
  B risky).

## Tasks

- [ ] 1. Phase 0 — Establish and verify the dual-boot recovery invariant
  - [ ] 1.1 Verify the Other_Partition is an independent safety net
    - Reboot into the Other_Partition (for a Win11-targeted risky step, boot the Windows
      10 partition). Confirm it boots to the desktop on its own.
    - Confirm its data is accessible: open the User's key data folders and successfully
      open at least one important file from that partition.
    - Record: Other_Partition boots independently = YES/NO; data accessible = YES/NO. Do
      NOT proceed to any Risky_Step unless both are YES.
    - Expected observation: the machine can lose the affected partition and still retain
      data access via the Other_Partition — the dual-boot safety net is proven.
    - _Requirements: 5A.1, 5A.2, 5.2, 5.4_

  - [ ] 1.2 Confirm or allocate best-effort System Restore point space
    - `Win+R` -> `SystemPropertiesProtection` -> select the affected system drive. If
      System Protection is Off, turn it On and allocate a few GB **if free space
      permits**.
    - Both partitions are ~90% full, so a restore point MAY NOT be possible. Record:
      restore point feasible = YES / NO (insufficient free space).
    - If NO, do **not** delete data blindly to force space — the plan still proceeds
      under the Other_Partition safety net plus the documented per-step reversal. The
      restore point is **best-effort, never mandatory**.
    - _Requirements: 5A.3, 5.5, 5.6_

  - [ ] 1.3 Enumerate the Forbidden_Actions (guard for the whole plan)
    - Record the Forbidden_Actions that are excluded for the remainder of the plan
      regardless of hypothesis: **UEFI/firmware flashing**, **whole-disk operations**,
      **partition-table changes** (create/delete/resize/move, MBR↔GPT), and **shared boot
      manager / EFI System Partition edits**.
    - Rationale: with no backup and both partitions ~90% full, each of these could brick
      the machine or corrupt the disk and take **both** partitions down at once. None is
      ever attempted; there is **no data-backup step** in this phase.
    - Expected observation: a written, acknowledged Forbidden_Actions list the User can
      recognize and refuse if any later step appears to require one.
    - _Requirements: 5A.4, 5A.5, 4.5, 4.6, 5.8, 5.9_

- [ ] 2. Phase 1 — Build the reproduction harness
  - [ ] 2.1 Create the Blender 2.93 launch harness script
    - Author `repro-harness.ps1` (per design Component 1) that timestamps the run,
      launches Blender 2.93 with its default scene via `Start-Process`, records the
      Windows build and NVIDIA driver version, waits a 30s observation window, then
      records the outcome to `dgpu-repro-log.txt`.
    - The script writes its log to the **Desktop** (`$env:USERPROFILE\Desktop\...`) —
      outside the repository working copy — so raw evidence never lands in the repo by
      default. It installs nothing and needs no interaction beyond starting it from an
      elevated PowerShell prompt.
    - Expected observation: running the script produces a timestamped log with
      `RUN START` / `RUN END` markers and an `OUTCOME:` line.
    - _Requirements: 1.1, 1.4, 2.2, 12.2, 14.1_

  - [ ]* 2.2 Verify the harness is the single provocation with a deterministic classifier
    - **Property 5: Single provocation across all hypotheses**
    - **Validates: Requirements 1.2, 1.4**
    - Confirm the harness is the only trigger referenced by every hypothesis test, and
      that the Disconnection_Event classifier table (hard removal vs TDR recover vs no
      failure) maps each run to exactly one outcome (Req 1.3).

- [ ] 3. Phase 2 — Single Windows 11 evidence-capture pass
  - [ ] 3.1 Configure public-repository evidence hygiene before capturing
    - Add a `.gitignore` entry covering the raw artifact patterns so evidence cannot be
      staged by accident: `*.evtx`, `dgpu-repro-log.txt`, `powercfg-*.txt`,
      `battery-*.html`, `energy-*.html`.
    - Confirm every capture command in this phase targets the **Desktop** (outside the
      repo working copy), so raw Evidence_Artifacts stay out of the repository by default.
    - Confirm no credentials, tokens, or secrets are introduced anywhere in the repo (no
      step in this plan needs any).
    - Expected observation: raw evidence is written outside the repo and the artifact
      patterns are git-ignored.
    - _Requirements: 14.1, 14.2, 14.4_

  - [ ] 3.2 Run the harness on Windows 11 and classify the outcome
    - Execute `repro-harness.ps1` from an elevated PowerShell window on Win11; repeat
      until the outcome is confirmed on every run (Req 1.5 expects consistent failure).
    - Classify each run using the design's observable criteria: hard removal (device
      absent / Code 43 / Kernel-PnP removal) vs TDR recover (Display 4101, device stays
      present) vs no failure.
    - Expected observation: a recorded, repeatable Disconnection_Event with a
      time-to-failure per run.
    - _Requirements: 1.3, 1.5, 12.3_

  - [ ] 3.3 Capture Event Viewer, Reliability Monitor, and Device Manager evidence
    - Event Viewer (`eventvwr.msc`): filter Windows Logs -> System (and PnP/WHEA
      channels) to the run window; record Display 4101, Kernel-PnP 219/411/441,
      WHEA-Logger 17/18, Kernel-Power 41, LiveKernelEvent 141; save selected events to
      `.evtx` on the Desktop (outside the repo).
    - Reliability Monitor (`perfmon /rel`): record every critical event in the run
      window; note whether it is a hardware critical event vs only an app crash.
    - Device Manager (`devmgmt.msc`): record the dGPU status text and error code
      (none / 43 / 12 / 31 / 10 / ABSENT), including the present-before / absent-after
      transition.
    - _Requirements: 2.1, 2.3, 2.4, 10.2, 10.4, 12.2, 12.3_

  - [ ] 3.4 Capture power configuration, driver version, and system information
    - Power: `powercfg /getactivescheme`; `powercfg /query > powercfg-win11.txt`;
      `powercfg /batteryreport`; `powercfg /energy /duration 60` (all written to the
      Desktop); extract PCIe ASPM and GPU/processor power subgroups.
    - Driver: `Get-CimInstance Win32_VideoController` (DriverVersion/DriverDate),
      `pnputil /enum-drivers` (locate the NVIDIA display `oemNN.inf` + publisher),
      `dxdiag` Display 2 (WDDM model); note certified vs generic "Game Ready" driver.
    - System: `msinfo32` / `winver` for OS build and UEFI/firmware version (recorded for
      the H4 diff only — never to be flashed).
    - Fill one Evidence Record row (design template) for the run.
    - _Requirements: 2.1, 2.5, 2.6, 9.2, 12.2_

- [ ] 4. Phase 3 — Windows 10 known-good baseline diff
  - [ ] 4.1 Boot Windows 10, capture the same evidence, and run the harness
    - Boot the Win10 partition; capture driver version, powercfg dump, PCIe/hot-plug
      settings, msinfo32, and export the System log around a run — using the same
      methods (and same Desktop-only evidence handling) as Phase 2.
    - Point the harness `$Blender` at the Win10 install and run it; record the outcome
      (expect **no** Disconnection_Event so the baseline stays verified known-good).
    - Expected observation: if Win10 also fails, the baseline is invalid — stop, suspect
      hardware (H1/H2) across both OSes, and do not trust OS/driver diffs.
    - _Requirements: 3.1, 3.6, 2.1_

  - [ ] 4.2 Fill the baseline diff worksheet
    - Complete both columns (Win10 known-good vs Win11 failing) and annotate the delta
      for: NVIDIA driver version, driver publisher/INF, active power scheme, PCIe ASPM,
      GPU power subgroup, hot-plug/removable flag, harness event set, harness outcome,
      OS build, UEFI/firmware version.
    - Expected observation: a completed worksheet that flags each "suspicious" delta,
      feeding H3 (driver), H4 (build), and H1 (power/ASPM).
    - _Requirements: 3.2, 3.3, 3.4, 3.5_

  - [ ]* 4.3 Verify baseline comparison completeness
    - **Property 8: Baseline comparison completeness**
    - **Validates: Requirements 3.2, 3.3, 3.4, 3.5**
    - Confirm all four dimensions (driver version, power policy, PCIe/hot-plug, event
      logs) have both a Win10 and a Win11 column captured with the same method on the
      same hardware.

- [ ] 5. Checkpoint — reversible evidence gathering complete (Forbidden-Actions reminder)
  - Ensure all evidence records and the diff worksheet are complete and consistent;
    confirm nothing so far has changed the machine's driver/OS state.
  - **Forbidden-Actions reminder:** regardless of what the evidence suggests, never
    perform a firmware/UEFI flash, a whole-disk operation, a partition-table change, or a
    shared boot manager / EFI System Partition edit — each risks **both** partitions at
    once and there is no backup to recover from. Ask the user if questions arise.
  - _Requirements: 4.5, 4.6, 5.8, 5.9_

- [ ] 6. Phase 4 — Run the discriminator
  - [ ] 6.1 Classify the evidence record to a leading hypothesis
    - Apply the discriminator decision tree / pseudocode: first split hard device
      removal (H1/H2) from TDR recover (H5), then route to H1/H2/H3/H4/H5 or AMBIGUOUS.
    - Record the leading hypothesis and its reversible-first followups.
    - Expected observation: exactly one leading hypothesis (or an explicit AMBIGUOUS
      result requiring a re-run with a tightened capture window).
    - _Requirements: 6.4, 10.4, 13.3_

  - [ ]* 6.2 Verify discriminator determinism and hard-removal/TDR separation
    - **Property 7: Discriminator determinism and hard-removal / TDR separation**
    - **Validates: Requirements 6.4, 10.4**
    - Confirm no single evidence record is routed to both a hard-removal hypothesis
      (H1/H2) and the TDR hypothesis (H5), and that S6 (recover-then-remove) is
      classified by terminal state.

- [ ] 7. Phase 4 — Reversible hypothesis tests and reversible remediations
  - [ ] 7.1 Run the H1 power-delivery test (battery vs AC)
    - Run the harness once on battery only and once on AC; inspect the battery report
      and energy report for degraded capacity or power-blocking devices.
    - Confirm signature S2 (hard removal + Kernel-Power 41, or fails on battery but not
      AC). Distinguishing observation: failure correlates with power source and the dGPU
      is removed (not a 4101 recovery).
    - If refuted (fails identically on AC, no Kernel-Power 41, no battery anomaly),
      proceed to H2.
    - _Requirements: 6.1, 6.2, 6.4, 13.3_

  - [ ] 7.2 Run the H2 physical-connection test (reseat / clean contacts / re-dock)
    - With Blender closed, safe-detach the tablet, power down, clean the base connector
      contacts, firmly re-dock, reboot, then run the harness; watch the dGPU
      appear/disappear in Device Manager on re-seat.
    - Confirm signature S3 (WHEA-Logger 17/18 PCIe errors, intermittent dGPU absence,
      or reseating changes behavior). This test is reversible.
    - If refuted (behavior identical regardless of reseating, no WHEA PCIe errors),
      proceed in reversible-first order.
    - _Requirements: 7.1, 7.2, 7.3, 7.4, 13.3_

  - [ ] 7.3 Apply the reversible H1 remediation (power plan / ASPM)
    - If H1 confirmed: record the original values first, keep AC connected during dGPU
      work, set the active power plan to Balanced/High performance, and disable
      aggressive PCIe ASPM via `powercfg`; re-run the harness to confirm.
    - Reversal: restore the recorded original power-plan / ASPM values (trivially
      reversible OS config).
    - _Requirements: 6.3, 13.1, 13.2_

  - [ ] 7.4 Execute the TDR conclusive measurement — Condition A (control, default)
    - Fix all other variables (same driver, AC power, same build). Record the current
      `TdrDelay` / `TdrDdiDelay` values (export/screenshot the key) — do **not** change
      them yet.
    - Run the harness N = 10 times at DEFAULT TdrDelay; for each run record
      time-to-failure and event class (TDR 4101-recover vs hard removal).
    - Expected observation: a Condition-A distribution to compare against Condition B.
      This step is reversible (read-only measurement).
    - _Requirements: 10.1, 10.2, 11.1, 11.2, 11.4_

- [ ] 8. RISK BOUNDARY — dual-boot recovery gate (nothing below runs without a verified Recovery_Point)
  - [ ] 8.1 Verify the dual-boot Recovery_Point immediately before any risky change
    - A verified `Recovery_Point` is **not** an external or full data backup (none is
      available). It requires ALL of:
      - **(a) MANDATORY** — the Other_Partition boots independently and can access its
        data (re-confirm task 1.1 still holds; for a Win11-targeted step the
        Other_Partition is Win10).
      - **(b) BEST-EFFORT** — a System Restore point labelled `pre-risky-YYYYMMDD` on the
        affected partition **where free disk space permits**; verify it in `rstrui.exe`.
        If ~90%-full disk space prevents it, this criterion is waived (Req 5.6).
      - **(c) MANDATORY** — a documented per-step reversal exists for the specific risky
        step about to run (see each 9.x task's Reversal line).
    - Reconfirm the Forbidden_Actions list (task 1.3): no firmware/UEFI flash, whole-disk
      operation, partition-table change, or shared boot manager / ESP edit will be
      performed below this line.
    - Precondition enforcement: no task at order 9.x may proceed unless (a) and (c) hold
      (and (b) where feasible).
    - Expected observation: the Other_Partition safety net is proven live and every 9.x
      step has a written reversal before any state is changed.
    - _Requirements: 5.1, 5.2, 5.3, 5.4, 5.5, 5.6, 5.7, 4.5, 4.6, 12.4_

- [ ] 9. Phase 4 — Risky remediations (partition-scoped; each gated by task 8.1; one variable at a time)
  - [ ] 9.1 Execute the TDR conclusive measurement — Condition B (treatment, raised TdrDelay)
    - **[GATE] Requires the verified dual-boot Recovery_Point from task 8.1.**
    - Raise `TdrDelay` to a single documented value (a partition-scoped registry change);
      run the harness N = 10 times and record time-to-failure and event class, exactly as
      Condition A.
    - Apply the conclusive criteria: CONCLUSIVE-AFFECTS (event class changes, failures
      stop, or mean time-to-failure shifts beyond within-condition variation),
      CONCLUSIVE-NO-EFFECT (distributions indistinguishable), or INCONCLUSIVE (increase
      N / tighten control — do **not** adopt the change).
    - Adopt the TDR-delay change as a mitigation only on CONCLUSIVE-AFFECTS supporting a
      genuine H5 timeout; prefer a real driver fix (H3/H4) over masking.
    - Reversal (within the affected partition): restore the original `TdrDelay` values (or
      delete the added keys), reboot; if unstable, System Restore to the best-effort
      point; if no restore point exists, boot the Other_Partition (Win10) to retain data
      access and manually revert the key.
    - _Requirements: 10.3, 11.3, 11.4, 5.7, 13.2_

  - [ ] 9.2 Apply the H3 remediation — clean driver reinstall + Surface-certified driver
    - **[GATE] Requires the verified dual-boot Recovery_Point from task 8.1.**
    - If H3 confirmed (Win11 runs a generic/non-certified driver differing from Win10,
      and/or Code 31): identify the NVIDIA display INF with `pnputil /enum-drivers`,
      remove it with `pnputil /delete-driver oemNN.inf /uninstall /force` (the built-in
      DDU equivalent — no third-party tool), reboot, install the Surface Book 2 certified
      graphics driver via the Surface driver channel / Windows Update, then re-run the
      harness and record the new evidence.
    - This is a partition-scoped change: it cannot compromise the Other_Partition.
    - Reversal (within the affected partition): Device Manager -> "Roll Back Driver", or
      System Restore to the best-effort point; if neither is available, the
      Other_Partition (Win10) remains the known-good, bootable safety net.
    - _Requirements: 8.1, 8.2, 8.3, 8.4, 5.7, 13.1, 13.2_

  - [ ] 9.3 Apply the H4 mitigation — update-channel / build deferral + newest certified driver (NO firmware)
    - **[GATE] Requires the verified dual-boot Recovery_Point from task 8.1.**
    - If H4 confirmed (driver matches the Win10 certified driver yet fails only on Win11,
      build differs):
      - *Driver-scoped first:* try the **newest certified driver revision** targeting the
        current Win11 build, via the Surface driver channel / Windows Update.
      - *Partition-scoped OS config (Risky, gated):* pause/defer the problematic Win11
        feature update or adjust the update channel on the Windows_11_Environment only —
        the Win10 partition is untouched.
    - **Firmware/UEFI flashing is explicitly EXCLUDED here** — it is a Forbidden_Action
      (a failed flash bricks the machine and takes both partitions with it, with no backup
      to recover from). Do **not** flash firmware/UEFI under any circumstances.
    - *Documented fallback (the natural fit for H4):* keep Windows 10 as the known-good
      environment for dGPU work until a compatible build/driver pairing ships. Win10 is
      both the known-good baseline and the Other_Partition safety net, so this fallback
      needs no risky change at all.
    - Reversal (within the affected partition): re-enable the update / revert the channel
      setting; System Restore where a point exists; Win10 fallback otherwise. There is no
      firmware step to reverse because firmware flashing is Forbidden.
    - _Requirements: 9.1, 9.2, 9.3, 9.4, 4.5, 5.7, 13.1, 13.2_

  - [ ]* 9.4 Verify reversible-first ordering, classification, exclusion, and gating held
    - **Property 1: Reversible-first ordering** — no Risky step ran before any Reversible
      step.
    - **Property 2: Total, correct three-way step classification** — every step is exactly
      one of {Reversible, Risky, Forbidden}; observational steps are Reversible;
      partition-scoped clean reinstall / OS-config changes are Risky.
    - **Property 3: Every Forbidden_Action is excluded from the ordered steps** — no
      firmware/UEFI flash, whole-disk op, partition-table change, or shared boot
      manager / ESP edit appears anywhere in tasks 1–9.
    - **Property 4: Every risky step is dual-boot-recovery-gated and reversible** — tasks
      9.1–9.3 each ran only after task 8.1 (Other_Partition bootable + data-accessible;
      best-effort restore point where space permits; documented per-step reversal) and
      none can endanger both partitions at once.
    - **Property 10: Refuted hypotheses advance in reversible-first order.**
    - **Validates: Requirements 4.1, 4.2, 4.3, 4.4, 4.5, 4.6, 5.1, 5.2, 5.3, 5.4, 5.5, 5.6, 5.7, 5.8, 5.9, 8.4, 13.3**

- [ ] 10. Pre-commit evidence hygiene — public-repository review gate
  - [ ] 10.1 Run the pre-commit clean-content verification before any commit
    - Confirm no raw Evidence_Artifact is staged (`dgpu-repro-log.txt`, `*.evtx`,
      `battery-*.html`, `energy-*.html`, `powercfg-*.txt`) unless it has been sanitized.
    - If an evidence excerpt must be committed, sanitize it first: replace the **computer
      name** with `<HOST>`, the **Windows account name** (including in `C:\Users\<name>\`
      paths) with `<USER>`, and **hardware/battery serial numbers** with `<SERIAL>`.
      Prefer a small hand-sanitized excerpt over a full dump.
    - `grep` the staged content for the computer name, the Windows account name, and any
      serial numbers -> require zero hits; `grep` for credential-like patterns
      (`password`, `token`, `secret`, `api_key`, `BEGIN PRIVATE KEY`) -> require zero hits.
    - Do a manual read-through to confirm the diff would withstand public review.
    - Expected observation: every staged change is free of PII, credentials, and secrets.
    - _Requirements: 14.2, 14.3, 14.4, 14.5, 14.6_

  - [ ]* 10.2 Verify committed repository content is free of PII and secrets
    - **Property 13: Committed repository content is free of PII and secrets**
    - **Validates: Requirements 14.1, 14.2, 14.3, 14.4, 14.5, 14.6**
    - Confirm raw Evidence_Artifacts default to a location outside the repo working copy,
      the `.gitignore` covers the artifact patterns, and no committed content contains PII
      (computer name, Windows account name in paths, hardware/battery serial numbers) or
      any credential/token/secret.

- [ ] 11. Final checkpoint — resolution confirmed and machine in a known state
  - Confirm the confirmed hypothesis is paired with an applied remediation and the harness
    outcome after remediation is recorded; ensure the machine is either fixed on Win11 or
    safely on the Win10 fallback, with every risky change reversible within the affected
    partition and the Other_Partition still a live safety net. Confirm no Forbidden_Action
    was ever performed. Ask the user if questions arise.

## Notes

- Tasks marked with `*` are optional verification tasks (they check that a design
  correctness property held); they can be skipped for a faster path but are recommended
  on critical infrastructure.
- Every task references specific requirement clauses for traceability, and each
  verification task references the design correctness property it checks.
- **Recovery is dual-boot, not backup.** No external or full data backup is available
  (both partitions ~90% full). A verified `Recovery_Point` = Other_Partition bootable +
  data-accessible (mandatory) + best-effort System Restore point where space permits +
  documented per-step reversal (mandatory). It is never an external backup (Req 5.1).
- The **RISK BOUNDARY** (task 8) is a hard gate: tasks 9.1–9.3 must not run without the
  verified dual-boot Recovery_Point from task 8.1 (Req 5).
- **Forbidden_Actions are excluded everywhere:** firmware/UEFI flashing, whole-disk
  operations, partition-table changes, and shared boot manager / EFI System Partition
  edits never appear in any task, because each risks both partitions at once with no
  backup to recover from (Req 4.5, 4.6, 5.8, 5.9; Property 3). H4 (task 9.3) is steered to
  driver/build actions and the Win10 fallback instead of firmware.
- **Public-repo hygiene:** raw evidence stays on the Desktop (outside the repo) and is
  git-ignored (task 3.1); a pre-commit gate (task 10) verifies no PII, credentials, or
  secrets are committed so all content withstands public review (Req 14; Property 13).
- Only built-in Windows tooling is used (Event Viewer, Reliability Monitor, Device
  Manager, powercfg, pnputil, dxdiag, msinfo32); no third-party software is installed
  (Req 2.2, Property 6).
- The reproduction harness (task 2.1) is the single provocation for every hypothesis
  (Req 1.2, Property 5).
- The TDR-delay change is never re-prescribed until the A/B protocol (Condition A in
  task 7.4, Condition B in task 9.1) yields a conclusive-affects result (Req 11.3/11.4,
  Property 11).

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1.1", "1.2", "1.3", "2.1"] },
    { "id": 1, "tasks": ["2.2", "3.1"] },
    { "id": 2, "tasks": ["3.2"] },
    { "id": 3, "tasks": ["3.3", "3.4"] },
    { "id": 4, "tasks": ["4.1"] },
    { "id": 5, "tasks": ["4.2"] },
    { "id": 6, "tasks": ["4.3", "6.1"] },
    { "id": 7, "tasks": ["6.2", "7.1", "7.2"] },
    { "id": 8, "tasks": ["7.3", "7.4"] },
    { "id": 9, "tasks": ["8.1"] },
    { "id": 10, "tasks": ["9.1"] },
    { "id": 11, "tasks": ["9.2"] },
    { "id": 12, "tasks": ["9.3"] },
    { "id": 13, "tasks": ["9.4"] },
    { "id": 14, "tasks": ["10.1"] },
    { "id": 15, "tasks": ["10.2"] }
  ]
}
```
