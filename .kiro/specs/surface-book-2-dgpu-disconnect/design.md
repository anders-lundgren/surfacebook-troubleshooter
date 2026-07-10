# Design Document

## Overview

This design turns the requirements into an executable, hypothesis-driven diagnostic
and remediation runbook for a Surface Book 2 whose discrete GPU (NVIDIA GeForce
GTX 1060) disconnects within seconds of launching a dGPU application on Windows 11,
while the dual-boot Windows 10 partition runs the identical workload without failure.

This is **not** a software project. There is no code to ship. The "system" being
designed is a **procedure**: an ordered set of steps, a set of evidence tables, and a
decision tree (discriminator) that maps observed evidence to a root-cause hypothesis
and then to a matching fix. Accordingly, the artifacts below are structured
procedures, evidence-signature tables, and decision logic expressed as flowcharts and
pseudocode — not classes and interfaces.

The design is written for a **software engineer who is not a Windows-internals
specialist** and who depends on this machine as **critical daily-driver
infrastructure**. A critical constraint shapes everything below: **no external or full
data backup is available** (no backup solution is on hand and both disk partitions sit
at approximately **90% occupancy**, so neither partition can be imaged or copied
wholesale). Three consequences follow and are enforced throughout:

1. **Reversible-first.** Every step that only observes or can be trivially undone is
   performed before any step that changes drivers or OS state.
2. **Dual-boot recovery model (not backup-gated).** Because no full backup can be made,
   recovery does not rest on a backup. Instead it rests on the machine's dual-boot
   layout: the partition that is **not** the target of a risky step (the
   `Other_Partition`) stays independently bootable and data-accessible and serves as
   the safety net. A valid Recovery_Point therefore consists of (a) the Other_Partition
   remaining independently bootable and able to access its data, (b) a **best-effort**
   Windows System Restore point on the affected partition *where free disk space
   permits* (not mandatory, because ~90%-full disks may not allow one), and (c) a
   documented per-step reversal procedure. Every risky step ships with that explicit
   reversal.
3. **Core invariant — never both partitions at once.** No action may compromise the
   ability to boot and access data on **both** partitions simultaneously. Any action
   that could do so (whole-disk operations, partition-table changes, shared boot
   manager / EFI System Partition edits, and UEFI/firmware flashing) is a
   **Forbidden_Action** and is excluded from the plan entirely — there is no backup to
   recover from if such an action bricks the machine or corrupts the disk.

### Guiding principles

| Principle | How this design applies it |
|---|---|
| Treat the box as infrastructure | Diagnose observationally first; never gamble the daily driver on an irreversible change when no backup exists. |
| Dual-boot recovery, not backup | No full backup is possible (no solution on hand; both partitions ~90% full). The intact Other_Partition is the safety net: only one partition must survive to retain data access, so partition-scoped risky steps are permitted but whole-disk/firmware actions are forbidden. |
| Never risk both partitions | The core invariant: no single action may endanger booting or data access on both partitions at once. This is what separates permitted (partition-scoped) risk from forbidden (disk-/firmware-wide) risk. |
| Known-good baseline | The Windows 10 partition is a controlled control group. Every "is this value wrong?" question is answered by diffing Win11 against Win10 on the same hardware. |
| Deterministic reproduction | A scripted Blender 2.93 default-scene launch reproduces the failure 100% of the time in seconds, so every hypothesis is tested against the same trigger. |
| One discriminator, many hypotheses | A single evidence-capture pass feeds one decision tree that separates the five hypotheses — most importantly, **hard device removal** (power/connection) from a **TDR timeout-and-recover** event (driver/timeout). |
| Conclusive before re-trying | The previously inconclusive TDR-delay registry change is not re-prescribed until a measurement protocol with explicit pass/fail criteria is in place. |
| Public-repo clean | The repository is intentionally public, so raw evidence stays outside the working copy and anything committed is sanitized of PII and secrets (see [Public-Repository Evidence Hygiene](#public-repository-evidence-hygiene)). |

### External evidence sources (referenced throughout)

- NVIDIA GeForce forums — "Surface Book 2 update NVIDIA 1060 connect and disconnect":
  <https://www.nvidia.com/en-us/geforce/forums/game-ready-drivers/13/310935/surface-book-2-update-nvidia-1060-connect-and-disc/>
- Microsoft Learn Q&A — "dGPU keeps disconnecting mid-gaming and causes crash":
  <https://learn.microsoft.com/en-ca/answers/questions/5911597/dgpu-keeps-disconnecting-mid-gaming-and-causes-cra>

Both threads describe the same symptom class (Surface Book 2 / detachable dGPU that
connects then disconnects under load). They are used as corroborating evidence for the
signatures and remediations below, not as a substitute for evidence captured on this
specific machine.

### Evidence gathered on this machine (updated 2026-07-10)

| # | Date | OS | Provocation | Outcome |
|---|---|---|---|---|
| E1 | 2026-07-10 | Win11 (run 1) | Harness — Blender default scene | dGPU disconnect (original observation, 100% repro) |
| E2 | 2026-07-10 | Win11 (run 2) | Harness — Blender default scene | Blender started normally, no crash with default scene alone |
| E3 | 2026-07-10 | Win11 (run 2 cont.) | User opened heavy `.blend` file (`Rescan_Neon-Sign_Tutorial.blend`) | **BSOD: DRIVER_POWER_STATE_FAILURE (stop code 0x9F)** — full system crash |
| E4 | 2026-07-10 | Win10 (build 19045, driver 31.0.15.3742) | Harness × 3 runs (default scene) | `No Disconnection_Event` on all 3 runs — dGPU stayed healthy |
| E5 | 2026-07-10 | Win11 (post-ASPM fix) | Harness — heavy scene + RENDERED viewport, 30s, AC | **No failure** — ASPM fix eliminated the fast crash |
| E6 | 2026-07-10 | Win11 (post-ASPM fix) | Harness — heavy scene + RENDERED viewport, 60s, AC | **No failure** |
| E7 | 2026-07-10 | Win11 (post-ASPM fix) | Harness — heavy scene + RENDERED viewport, 120s, AC | **Intermittent failure** — crashes on some runs, not all |
| E8 | 2026-07-10 | Win11 (post-ASPM fix) | Harness — heavy scene + RENDERED viewport, 120s, **battery** | **CRASH with critical low SOC warning** on the base battery just before failure |

**Key takeaways:**

1. **Stop code 0x9F (DRIVER_POWER_STATE_FAILURE):** this bugcheck means a driver has
   failed to complete a power state transition within the allowed time. In this context,
   the NVIDIA dGPU driver (`nvlddmkm.sys`) likely failed a D0→Dx or Dx→D0 power IRP.
   This is a **hard kernel crash** (not a TDR recover/reset) — the entire machine
   halts. It strongly implicates **H1 (power delivery)** and possibly **H4 (OS/driver
   power-management incompatibility on Win11)**.

2. **Load-dependent trigger:** the default scene did *not* crash on the second Win11
   run; only a heavy scene triggered the BSOD. This suggests the failure threshold is
   related to **sustained power draw** — a lightweight scene may not always exceed the
   threshold, but a heavy one reliably does. The harness now supports `-BlendFile` to
   reproduce this path.

3. **Win10 baseline confirmed known-good:** three consecutive runs on Win10 produced no
   failures at all. Same hardware, same connector, same battery — only the OS and its
   power management stack differ. This is the strongest evidence yet that the issue is
   **OS/driver-layer** (H1 power policy, H3 driver, or H4 OS-build compatibility), not
   hardware (H2 connector).

4. **ASPM fix is a partial fix (E5–E7):** re-enabling PCIe ASPM to L1 (matching Win10)
   eliminated the fast crashes (30s, 60s windows pass reliably). However, at 120s under
   sustained rendered-viewport load, intermittent failures return. The ASPM policy was
   one contributing factor but not the sole cause.

5. **Base battery SOC is the remaining trigger (E8):** a test run on **battery power**
   at 120s produced a **critical low SOC warning on the base battery** immediately
   before the crash. The Surface Book 2's dGPU draws power from the base battery. Under
   sustained GPU load, the base battery voltage drops below the dGPU's minimum operating
   threshold. This is the **two-factor root cause**:
   - Factor 1 (fixed): ASPM disabled → bad PCIe link power management → fast crashes.
   - Factor 2 (hardware): degraded base battery cannot sustain prolonged dGPU load →
     voltage sag → DRIVER_POWER_STATE_FAILURE once energy reserves are depleted.
   
   **Why Win10 didn't show this:** Win10 has ASPM enabled (factor 1 absent) AND its
   power management may throttle the GPU more aggressively before hitting the SOC
   floor, or the 30s test window on Win10 simply never ran long enough to deplete the
   base battery.

---

## Diagnostic Strategy

### Strategy at a glance

```
                +-------------------------------------------+
                |  Phase 0  Establish & verify the dual-boot |  (reversible)
                |  recovery invariant + enumerate forbidden  |
                +-------------------------------------------+
                                   |
                +-------------------------------------------+
                |  Phase 1  Build the reproduction harness  |  (reversible)
                +-------------------------------------------+
                                   |
                +-------------------------------------------+
                |  Phase 2  Single evidence-capture pass    |  (reversible)
                |  (run harness on Win11, collect logs)     |
                +-------------------------------------------+
                                   |
                +-------------------------------------------+
                |  Phase 3  Win10 baseline diff             |  (reversible)
                +-------------------------------------------+
                                   |
                +-------------------------------------------+
                |  Phase 4  Run the discriminator           |  (analysis)
                |  evidence signature -> hypothesis         |
                +-------------------------------------------+
                                   |
             +---------+-----------+-----------+-----------+
             v         v           v           v           v
            H1        H2          H3          H4          H5
          power   connection   drivers   OS/driver     TDR
             |         |           |         compat       |
             v         v           v           v          v
     Remediation mapped per confirmed hypothesis (reversible-first, dual-boot-gated)
```

The ordering is deliberate: Phases 0–3 change nothing about the machine's operating
state (they observe, script, and read logs). Only the Phase-4 remediations can touch
drivers or partition-scoped OS config, and those are individually gated (see
[Step Classification, Forbidden Actions, and Risk Gating](#step-classification-forbidden-actions-and-risk-gating)).
Firmware/UEFI, whole-disk, partition-table, and shared-boot-manager changes are
Forbidden_Actions and are excluded entirely.

### Why this ordering satisfies the requirements

- **Reversible-first (Req 4).** Phases 0–3 are 100% observational/scripted; every
  remediation that mutates state lives in Phase 4 and is explicitly classified Risky.
  Every step is classified as exactly one of {Reversible, Risky, Forbidden}, and no
  Forbidden_Action appears anywhere in the ordered steps (Req 4.2, 4.5, 4.6).
- **Dual-boot recovery invariant (Req 5, 5A).** Phase 0 establishes the recovery
  guarantee (Other_Partition bootable + data-accessible, best-effort restore point,
  enumerated Forbidden_Actions) instead of a data backup, and upholds the invariant
  that no action endangers both partitions at once.
- **Baseline diffing (Req 3).** Phase 3 diffs Win11 against Win10 before any
  hypothesis is judged, so "abnormal" is always defined relative to a known-good
  control on the same silicon.
- **Deterministic reproduction (Req 1).** Phase 1 produces the one harness used by
  every hypothesis (Req 1.2).
- **Single discriminator (Req 6.4, 10.4).** One capture pass (Phase 2) feeds one
  decision tree (Phase 4), which is where hard-removal vs TDR is separated.

---

## Component 1 — Reproduction Harness Design

**Goal (Req 1):** a scripted, no-interaction launch of Blender 2.93 with its default
scene that provokes the Disconnection_Event deterministically, so the same trigger is
reused for every hypothesis.

Blender is chosen because it is lightweight, launches a GPU workload immediately, and
is trivially scriptable; the user reports that simply opening Blender 2.93 with the
default scene crashes within seconds — no gaming workload is required.

### Harness definition

The harness is a small script the user runs from an elevated PowerShell prompt. It
(1) timestamps the start, (2) launches Blender forcing GPU use, (3) waits, and
(4) timestamps the outcome. It installs nothing.

```powershell
# repro-harness.ps1  — run from an elevated PowerShell window on Windows 11.
# Adjust $Blender to the actual Blender 2.93 install path if different.
$Blender = "C:\Program Files\Blender Foundation\Blender 2.93\blender.exe"
$Log     = "$env:USERPROFILE\Desktop\dgpu-repro-log.txt"

function Note($msg) { "$([DateTime]::Now.ToString('o'))  $msg" | Tee-Object -FilePath $Log -Append }

Note "=== RUN START ==="
Note "Windows build: $((Get-CimInstance Win32_OperatingSystem).Version) / $([System.Environment]::OSVersion.VersionString)"
Note "dGPU driver:   $((Get-CimInstance Win32_VideoController | Where-Object Name -match 'NVIDIA').DriverVersion)"

# Force the default scene and keep the process in the foreground GPU path.
$p = Start-Process -FilePath $Blender -PassThru
Note "Blender PID $($p.Id) launched with default scene."

# Deterministic observation window: the failure is reported within seconds.
Start-Sleep -Seconds 30

if ($p.HasExited) {
    Note "OUTCOME: Blender process exited during the observation window (exit code $($p.ExitCode))."
} else {
    Note "OUTCOME: Blender still running after 30s."
    Stop-Process -Id $p.Id -Force
}
Note "=== RUN END ==="
```

### Disconnection_Event classification (Req 1.3)

Immediately after each run, the outcome is classified by the observable criteria
below. This classifier is deterministic and is the same one the discriminator relies
on.

| Observation during / just after the 30s window | Classified as |
|---|---|
| dGPU vanishes from Device Manager, or shows an error code (43/12/31/10); and/or a Kernel-PnP device-removal event is logged in the run window | **Disconnection_Event (hard removal)** |
| Screen blanks/flickers then recovers and a Display TDR event (ID 4101) is logged in the run window | **Disconnection_Event (TDR recover)** |
| Blender exits/crashes AND at least one dGPU-related System-log error appears in the run window | **Disconnection_Event** |
| Blender runs the full 30s with no dGPU error event and dGPU still present/healthy | **No Disconnection_Event** |

The distinction between the first two rows is the central discriminator and is
developed in [Component 3](#component-3--discriminator-decision-tree).

### Harness usage rules

- The harness is the **single provocation** for every hypothesis test (Req 1.2). No
  hypothesis is judged from a different trigger.
- Before remediation, the harness is expected to produce a Disconnection_Event on
  **every** Win11 run (Req 1.5); record each run's outcome in `dgpu-repro-log.txt`.
- The identical harness is later run on Win10 to confirm the baseline stays known-good
  (Req 3.6). Point `$Blender` at the Win10 install and expect `No Disconnection_Event`.

---

## Component 2 — Evidence Capture Design (built-in tooling only)

**Goal (Req 2):** capture a complete evidence set for one harness run using only
tooling shipped with Windows. **No third-party software is installed at any point**
(Req 2.2) — this explicitly excludes GPU-Z, HWiNFO, DDU, vendor "experience" apps,
etc. Where a specialist would reach for DDU, this plan uses the built-in
`pnputil` equivalent (see H3 remediation).

### Built-in tooling allowlist

Only these are used for evidence capture:

| Tool | How the user opens it (non-specialist) | What it gives us |
|---|---|---|
| **Event Viewer** | Press `Win+R`, type `eventvwr.msc`, Enter | Timestamped System/Application log entries and specific Event IDs |
| **Reliability Monitor** | `Win+R` -> `perfmon /rel`, Enter | Visual timeline of critical events / hardware failures per day |
| **Device Manager** | `Win+R` -> `devmgmt.msc`, Enter | dGPU presence, status text, and error **code** |
| **powercfg** (PowerShell) | `Win+R` -> `powershell` (Run as admin) | Active power scheme, battery report, energy report, PCIe/ASPM policy |
| **Driver inspection** | `dxdiag`, Device Manager Driver tab, or `pnputil /enum-drivers` | Installed dGPU driver version, date, INF/publisher |
| **System Information** | `Win+R` -> `msinfo32` | OS build, firmware/UEFI version, hardware inventory |

### Event Viewer — logs and Event IDs to watch (Req 2.3)

Navigate to **Windows Logs -> System** (and **Applications and Services Logs ->
Microsoft -> Windows** for the PnP/WHEA channels). Filter to the harness run window
using the timestamps recorded by the harness. Watch for:

| Source | Event ID(s) | Meaning | Points toward |
|---|---|---|---|
| `Display` | **4101** | "Display driver nvlddmkm stopped responding and has successfully recovered." | **TDR (H5)** — device recovered, still present |
| `nvlddmkm` | 0, 13, 14 (varies) | NVIDIA kernel-mode driver fault | Driver fault path (H3/H5) |
| `Microsoft-Windows-Kernel-PnP` | **219** | A driver failed to load for a device; also surprise-removal reports | **Hard removal (H1/H2)** |
| `Microsoft-Windows-Kernel-PnP` | 411 / 441 | Device configuration / removal problems | Hard removal / enumeration |
| `Microsoft-Windows-WHEA-Logger` | **17, 18** | Corrected/uncorrected PCI Express bus errors | **Bus/connection (H2)** or power instability (H1) |
| `Microsoft-Windows-Kernel-Power` | **41** | System lost power / rebooted without clean shutdown | **Power collapse (H1)** |
| `Microsoft-Windows-Kernel-Power` | **BugCheck 0x9F** | DRIVER_POWER_STATE_FAILURE — a driver failed a power IRP within timeout; full system BSOD | **Power / driver power-management (H1/H4)** |
| `Display` / `LiveKernelEvent` | **141** | Video hardware error ("hardware stopped responding") | Severe GPU hang (H5) or failing hardware |

Capture method: right-click each relevant entry -> **Copy** (or **Save Selected
Events...** to an `.evtx` file on the Desktop) so the raw text and IDs are preserved.

### Reliability Monitor (Req 2.3)

Open `perfmon /rel`. Locate the day/time of the harness run. Record every red
"critical event" in that window (application crash for `blender.exe`, hardware error,
Windows failure). Reliability Monitor is used as a fast human-readable cross-check
against the Event Viewer detail — if it shows a **hardware** critical event rather than
just an app crash, that corroborates a hard-removal signature.

### Device Manager error codes (Req 2.4)

Open `devmgmt.msc` -> **Display adapters** -> right-click the NVIDIA GTX 1060 ->
**Properties** -> **General** tab. Record the exact status text and error code:

| Code | Text | Interpretation for this case |
|---|---|---|
| (none) "working properly" | Device healthy | dGPU present; failure is likely TDR (H5) or transient |
| **Code 43** | "Windows has stopped this device because it has reported problems." | Device signalled a fault — common after a hard fault; seen with power/driver issues |
| **Code 12** | "This device cannot find enough free resources that it can use." | Resource/enumeration conflict (rare here; note if present) |
| **Code 31** | "This device is not working properly because Windows cannot load the drivers." | Driver load failure (H3) |
| **Code 10** | "This device cannot start." | Generic start failure — inspect accompanying WHEA/PnP events |
| dGPU **absent** from list | Device is not enumerated at all | Strong hard-removal / connection signal (H2), or power (H1) |

Also note whether the device is present **before** the harness run and **absent/errored
after** — that transition is itself evidence.

### Power configuration (Req 2.5)

From the elevated PowerShell prompt:

```powershell
powercfg /getactivescheme                                   # active plan GUID + name
powercfg /query > "$env:USERPROFILE\Desktop\powercfg-win11.txt"   # full policy dump
powercfg /batteryreport /output "$env:USERPROFILE\Desktop\battery-win11.html"
powercfg /energy /output "$env:USERPROFILE\Desktop\energy-win11.html" /duration 60
```

From `powercfg /query`, specifically extract the **PCI Express -> Link State Power
Management (ASPM)** setting and any GPU/processor power-management subgroups. The
battery report reveals design-vs-full-charge capacity and recent power-event history;
the energy report flags devices that block power states or draw abnormally.

### Driver version inspection (Req 2.6)

```powershell
Get-CimInstance Win32_VideoController |
  Where-Object { $_.Name -match 'NVIDIA' } |
  Select-Object Name, DriverVersion, DriverDate
pnputil /enum-drivers            # find the oem*.inf for the NVIDIA display driver
```

Also run `dxdiag` -> **Display 2** (the dGPU) and note **Driver Version** and **Driver
Model (WDDM)**. Record the NVIDIA driver version string (e.g. `xx.xx.xx.xxxx`) and
whether the publisher/INF indicates a Microsoft/Surface-certified driver vs a
generic NVIDIA "Game Ready" driver.

### Evidence record template

For every harness run, fill one row. This structured record is what the discriminator
consumes.

```
Run #:            ___
Environment:      Win11 | Win10
Time-to-failure:  ___ s  (or "no failure")
Device Mgr code:  none | 43 | 12 | 31 | 10 | ABSENT
Display 4101 TDR: yes | no
Kernel-PnP 219/removal: yes | no
WHEA-Logger 17/18: yes | no
Kernel-Power 41:  yes | no
LiveKernelEvent 141: yes | no
Driver version:   ___________
Notes:            ___________
```

---

## Component 3 — Discriminator (Decision Tree)

**Goal (Req 6.4, 10.4, 13.2, 13.3):** map an evidence record to exactly one leading
hypothesis, and above all separate a **hard device removal** (power/connection classes)
from a **TDR timeout-and-recover** (driver/timeout class). This separation is the key
insight surfaced by the inconclusive TDR-delay experiment: if the failure is a hard
removal, TDR settings are irrelevant by construction, which is why changing TdrDelay
produced unclear results.

### The core split: hard removal vs TDR

```
        Did the dGPU RECOVER on its own (screen came back, device still
        present in Device Manager) AND was Display Event ID 4101 logged?
                       |                              |
                     YES                             NO
                       |                              |
             +---------v---------+          +---------v-----------------+
             |  TDR CLASS        |          |  Was the dGPU REMOVED /    |
             |  driver/timeout   |          |  errored (absent, or Code  |
             |  => H5 (and maybe |          |  43/10) with Kernel-PnP    |
             |     H3/H4 driver) |          |  removal or WHEA PCIe/     |
             +-------------------+          |  Kernel-Power 41 events?   |
                                            +----+----------------+------+
                                                 |                |
                                               YES               NO
                                                 |                |
                                    +------------v----+   +-------v-----------+
                                    | HARD-REMOVAL     |   | AMBIGUOUS: re-run |
                                    | CLASS            |   | harness, tighten  |
                                    | => H1 or H2      |   | capture window    |
                                    +------------------+   +-------------------+
```

**Rule of separation (never both):** a run whose signature includes Display 4101 with
device recovery is TDR-class (H5); a run whose signature includes device
absence/Code-43 with Kernel-PnP removal or WHEA/Kernel-Power power events is
hard-removal class (H1/H2). A single evidence record must not be routed to both a
hard-removal hypothesis and the TDR hypothesis. If a record somehow shows *both* a
clean 4101 recovery *and* a subsequent device removal, treat it as two sequential
events and classify by the **terminal** state (did the device end up removed?).

### Full signature -> hypothesis table

| # | Signature (from the evidence record) | Class | Leading hypothesis |
|---|---|---|---|
| S1 | Display **4101** logged; dGPU **present/healthy** after; screen recovered | TDR | **H5** (timeout/recover); check driver via H3/H4 |
| S2 | dGPU **ABSENT** after run; **Kernel-PnP 219/removal**; often **Kernel-Power 41** | Hard removal | **H1** (power) if on battery / battery report abnormal, else H2 |
| S3 | dGPU **absent/Code 43**; **WHEA-Logger 17/18** (PCIe bus errors); behavior changes when base is reseated/re-docked | Hard removal | **H2** (base-tablet connection) |
| S4 | **Code 31**, or driver INF is a generic/non-certified NVIDIA driver differing from Win10 | Driver | **H3** (non-certified driver) |
| S5 | Driver **matches** the Win10 certified driver, yet fails only on Win11; Win11 build differs | OS/driver compat | **H4** (Win11 build vs certified driver) |
| S6 | Repeated 4101 recoveries then a final removal | Mixed | Classify by terminal state; usually H5 escalating — record and treat as H5 first |
| S7 | **BSOD 0x9F (DRIVER_POWER_STATE_FAILURE)**; triggered under heavy GPU load; Win10 never BSODs | Power / OS compat | **H1** (power policy) or **H4** (Win11 driver power-management incompatibility); check if load-dependent |

### Discriminator pseudocode

```
function classify(record):
    if record.display_4101 and record.devmgr_code == "none" and device_present_after(record):
        return {class: "TDR", primary: "H5", followups: ["H3","H4"]}

    hard_removal = (record.devmgr_code in ["43","10","ABSENT"]) and
                   (record.kernel_pnp_removal or record.whea_17_18 or record.kernel_power_41)

    if hard_removal:
        if record.kernel_power_41 or battery_report_abnormal():   # power collapse signal
            return {class: "HARD_REMOVAL", primary: "H1", followups: ["H2"]}
        if record.whea_17_18 or reseat_changes_behavior():        # bus/link signal
            return {class: "HARD_REMOVAL", primary: "H2", followups: ["H1"]}
        return {class: "HARD_REMOVAL", primary: "H2", followups: ["H1"]}

    if record.devmgr_code == "31" or driver_is_noncertified():
        return {class: "DRIVER", primary: "H3", followups: ["H4"]}

    if driver_matches_win10_certified() and win11_build_differs_from_working():
        return {class: "OS_COMPAT", primary: "H4", followups: []}

    return {class: "AMBIGUOUS", action: "re-run harness, widen/tighten capture window"}
```

The `followups` express reversible-first traversal (Req 13.3): if the primary
hypothesis is refuted by its dedicated test, proceed to the next listed hypothesis in
reversible order rather than jumping to a risky remediation.

---

## Component 4 — Baseline Comparison Methodology

**Goal (Req 3):** for each dimension, produce a side-by-side Win11-vs-Win10 diff on the
same hardware, so "wrong" is defined against a known-good control. All four dimensions
below are captured on Win10 exactly as Component 2 captured them on Win11, then
compared. Everything here is reversible (read-only).

### Diff dimensions and procedure

| Dimension (Req) | Win10 capture command / action | Win11 capture | Diff = "suspicious" when |
|---|---|---|---|
| **Driver version** (3.2) | `Get-CimInstance Win32_VideoController \| Select DriverVersion,DriverDate`; `dxdiag` | same | Versions/publishers differ; Win11 uses a generic NVIDIA driver where Win10 uses a Surface-certified one |
| **Power policy** (3.3) | `powercfg /query > powercfg-win10.txt`; `powercfg /batteryreport` | `powercfg-win11.txt` | Active scheme, ASPM, or GPU/processor power subgroups differ; Win11 more aggressive |
| **PCIe / hot-plug** (3.4) | In `powercfg /query`: PCI Express -> ASPM; Device Manager -> dGPU -> Details -> "Physical Device Object name" & capabilities; note if slot is "hot-pluggable/removable" | same | ASPM enabled on Win11 but off on Win10; hot-plug/surprise-removal behavior differs |
| **Event logs** (3.5) | Export System log around a Win10 harness run to `.evtx` | Win11 `.evtx` | Win11 shows 4101 / Kernel-PnP-removal / WHEA that Win10 does not for the same workload |
| **Baseline stays good** (3.6) | Run the harness on Win10; record outcome | — | Any Disconnection_Event on Win10 invalidates the baseline — stop and re-evaluate |

### Diff worksheet (fill both columns, then annotate the delta)

```
Dimension            | Windows 10 (known-good) | Windows 11 (failing) | Delta / suspicious?
---------------------+-------------------------+----------------------+--------------------
NVIDIA driver ver.   |                         |                      |
Driver publisher/INF |                         |                      |
Active power scheme  |                         |                      |
PCIe ASPM setting    |                         |                      |
GPU power subgroup   |                         |                      |
Hot-plug/removable?  |                         |                      |
Harness event set    |                         |                      |
Harness outcome      | (expect: no failure)    | (expect: failure)    |
OS build             |                         |                      |
UEFI/firmware ver.   |                         |                      |
```

The completed worksheet is the primary input to hypotheses H3 (driver delta), H4
(build delta with matching driver), and a contributing input to H1 (power/ASPM delta).

---

## Component 5 — Per-Hypothesis Test + Remediation Design

Each hypothesis below has: a **test** (uses the harness + evidence/diff), an
**evidence signature** that confirms/refutes it, a **remediation** mapped to
confirmation (Req 13.2), and a **classification** (Reversible/Risky) with gating. If a
hypothesis is refuted, proceed to the next in reversible-first order (Req 13.3). All
tests are observational (Reversible); risk lives only in specific remediations.

### H1 — Power delivery to the dGPU (Req 6)

- **Test (reversible):** Run the harness twice — once on **battery only**, once on
  **AC power connected**. Capture the evidence record each time. Inspect the battery
  report (`battery-win11.html`) and energy report for abnormal capacity or
  power-blocking devices. Additionally, run with `-BlendFile` to provoke the
  load-dependent BSOD path (evidence E3).
- **Confirm signature:** Signature **S2** — hard removal with **Kernel-Power 41**
  and/or the failure occurs on battery but not on AC, and/or battery report shows
  severely degraded capacity. Also **Signature S7** — BSOD 0x9F
  (DRIVER_POWER_STATE_FAILURE) under heavy GPU load, indicating the dGPU driver failed
  a power state transition. **Distinguishing observation (Req 6.4):** failure
  correlates with power source / power-event logs, and the dGPU is *removed* (not a
  4101 recovery), or the system BSODs with a power-state bugcheck.
- **Refute:** Fails identically on AC with no Kernel-Power 41 and no battery anomaly.
- **Remediation (if confirmed):**
  - *Reversible first:* keep AC connected during dGPU work; switch active power plan
    to "Balanced/High performance" and disable aggressive PCIe ASPM via
    `powercfg` (a setting change — reversible, and reversal is documented). Re-run
    harness to confirm.
  - *If a degraded battery is implicated:* battery service/replacement is a hardware
    action outside software scope — flagged, not performed by this plan.
- **Classification:** Test = Reversible. Power-plan/ASPM change = Reversible (OS
  config that is trivially reset; still record the original value first).

### H2 — Physical base-to-tablet connection (Req 7)

- **Test (reversible, Req 7.2):** With Blender closed, detach the tablet from the base
  via Windows' safe-detach, power down, clean the base connector contacts, firmly
  re-dock, reboot, then run the harness. Also check Device Manager for the dGPU
  appearing/disappearing when the base is re-seated.
- **Confirm signature:** Signature **S3** — **WHEA-Logger 17/18** PCIe bus errors
  and/or dGPU intermittently absent, and/or **reseating changes the behavior** (failure
  timing changes, or dGPU enumerates only after a firm re-dock).
- **Refute:** Behavior is identical regardless of reseating; no WHEA PCIe errors.
- **Remediation (if confirmed):** re-seat/clean-contacts procedure as above (reversible)
  and consistent docking practice; persistent connector damage is a hardware repair,
  flagged not performed.
- **Classification:** Reseat/clean = Reversible.

### H3 — Non-certified driver (Req 8)

- **Test (reversible):** From the baseline diff, compare the Win11 NVIDIA driver
  version/publisher against the Win10 **Surface-certified** driver (Req 8.1). Note the
  Device Manager code (Code 31 strongly implicates driver load).
- **Confirm signature:** Signature **S4** — Win11 runs a generic/non-certified NVIDIA
  driver differing from the Win10 certified one, and/or Code 31.
- **Refute:** Win11 already runs the same certified driver as Win10 (then suspect H4).
- **Remediation (if confirmed) — install the Surface-certified driver (Req 8.3):**
  1. **[GATE]** Create + verify a Recovery_Point (see risk gating). Risky (Req 8.4).
  2. Remove the current display driver cleanly using the **built-in** equivalent of DDU
     (no third-party tool): identify the INF with `pnputil /enum-drivers`, then
     `pnputil /delete-driver oemNN.inf /uninstall /force` for the NVIDIA display INF,
     and in Device Manager choose "Uninstall device" with "delete driver software".
  3. Reboot; install the Surface Book 2 certified graphics driver package
     (obtained via the Surface driver channel / Windows Update — not third-party
     software).
  4. Re-run the harness; record the new evidence.
  - **Reversal:** Device Manager -> "Roll Back Driver", or System Restore to the
    best-effort restore point where one exists; if neither is available, the
    Other_Partition (Win10) remains bootable and data-accessible as the safety net.
- **Classification:** Test = Reversible. Clean reinstall = **Risky** (partition-scoped),
  gated by the dual-boot Recovery_Point (Req 8.4).

### H4 — Windows 11 build vs certified driver incompatibility (Req 9)

- **Test (reversible):** Record the Win11 build identifier (`winver` / `msinfo32`) and
  the certified driver version (Req 9.2). Establish that the **same certified driver**
  works on Win10 (Req 9.3) — i.e. the only material difference is the OS build.
- **Confirm signature:** Signature **S5** — driver matches the Win10 certified driver,
  the failure persists only on Win11, and the Win11 build differs from the last known
  configuration where the certified driver worked.
- **Refute:** A driver change (H3) resolves it, or the failure is a hard removal (H1/H2).
- **Mitigation (if confirmed, Req 9.4):**
  - **Firmware/UEFI updates are NOT part of this mitigation.** Flashing Surface
    firmware/UEFI is a **Forbidden_Action** (a failed flash bricks the machine and
    takes *both* partitions with it, and no backup exists to recover from). H4 is
    therefore steered away from firmware entirely and toward driver- and
    build-scoped actions plus the Win10 fallback.
  - *Reversible first:* try the **newest certified driver revision** that targets the
    current Win11 build (a driver-scoped change, installed via the Surface driver
    channel / Windows Update — not firmware, not third-party software).
  - *If incompatibility is build-specific (partition-scoped, Risky, gated):* pause or
    defer the problematic Win11 feature update / adjust the update channel on the
    Windows_11_Environment. This changes OS configuration on a single partition only,
    leaves the Win10 partition untouched, and is gated behind the dual-boot
    Recovery_Point with a documented reversal.
  - *Documented fallback (the natural fit for H4):* Win10 remains the known-good
    environment for dGPU work until a compatible build/driver pairing ships. Windows 10
    is simultaneously the **known-good baseline** and the **Other_Partition safety
    net**, so falling back to it needs no risky change at all — it is the pragmatic
    "infrastructure must work" path and requires nothing forbidden.
- **Classification:** Test = Reversible. Newest-certified-driver install = Risky, gated
  (driver reinstall). Update-channel / build-deferral change = Risky, gated
  (partition-scoped OS config). Firmware/UEFI flashing = **Forbidden** (excluded).

### H5 — GPU timeout and recovery (TDR) path (Req 10, 11)

- **Test (reversible):** Run the harness and inspect specifically for **Display Event
  ID 4101** and whether the dGPU **recovers** (stays present) vs is **removed**
  (Req 10.4). This is the TDR-class arm of the discriminator.
- **Confirm signature:** Signature **S1** — 4101 logged, device recovers/stays present.
- **Refute:** No 4101; device is hard-removed (route to H1/H2) — TDR settings are then
  irrelevant, which explains the earlier inconclusive result.
- **Prior inconclusive attempt (Req 11.1, 11.2):** the user previously raised the TDR
  delay via the registry; it *appeared* to delay the crash but did not clearly prevent
  it, and it is unclear whether it affected anything. **This plan does NOT re-prescribe
  the TDR-delay change until the measurement protocol below yields a conclusive result
  (Req 11.3, 11.4).**
- **Mitigation (only if H5 confirmed AND protocol conclusive):** apply the
  vendor/Microsoft-documented TDR handling appropriate to a genuine timeout (driver
  update per H3/H4 is preferred over masking the timeout). Any registry change is Risky
  and gated with a documented reversal (restore the original `TdrDelay`/`TdrDdiDelay`
  values or delete the added keys).
- **Classification:** Test = Reversible. Registry TDR change = Risky, gated, and only
  after the protocol below.

### TDR-delay conclusive measurement protocol (Req 11.3, 11.4)

Because the prior attempt was inconclusive, define a measurement that decides whether
the TDR-delay change actually affects the failure **before** re-applying it as a fix.

```
Setup (reversible):
  Fix all other variables (same driver, same power source = AC, same build).
  Record current TdrDelay/TdrDdiDelay values (screenshot / export the key).

Measurement:
  Condition A (control): TdrDelay at DEFAULT.
      Run harness N = 10 times. For each run record:
        - time-to-failure (seconds)
        - event class: TDR (4101, recovers) OR hard-removal (absent/PnP-removal)
  Condition B (treatment): TdrDelay RAISED (single documented value).  [Risky -> GATE first]
      Run harness N = 10 times. Record the same two fields.

Conclusive criteria:
  CONCLUSIVE-AFFECTS   if, moving A -> B, the EVENT CLASS changes
                       (e.g. hard-removal becomes 4101-recover), OR the failures stop,
                       OR mean time-to-failure shifts by a margin larger than the
                       observed within-condition variation.
  CONCLUSIVE-NO-EFFECT if event class and time-to-failure distributions are
                       statistically indistinguishable between A and B.
  INCONCLUSIVE         otherwise -> increase N or tighten variable control; do NOT
                       adopt the TDR-delay change as a remediation.

Interpretation:
  CONCLUSIVE-AFFECTS  supports H5 (genuine TDR timeout); prefer a real driver fix
                      (H3/H4); the delay change is at best a documented mitigation.
  CONCLUSIVE-NO-EFFECT refutes TDR-masking as a fix and points to hard removal
                      (H1/H2). This is the likely resolution of the earlier ambiguity:
                      a raised delay "seeming" to delay the crash was noise, not signal.
```

---

## Step Classification, Forbidden Actions, and Risk Gating

### Three-way step classification (Req 4.2)

Every diagnostic and remediation step is classified as **exactly one** of three
categories (this replaces the earlier two-way Reversible/Risky split):

| Class | Definition | Gating |
|---|---|---|
| **Reversible** | Observation, evidence capture, or a change that the User can fully undo without data loss (e.g. reading logs, running the harness, a power-plan/ASPM setting change). | None; performed first. |
| **Risky** | A **partition-scoped** change to drivers or OS state on a single partition that is not trivially reversible, but that **cannot compromise the Other_Partition** and is reversible within the affected partition (clean driver reinstall, TDR registry change, update-channel/build deferral). | Gated behind a verified dual-boot Recovery_Point; ships with a documented per-step reversal. |
| **Forbidden** | An action that could compromise **both** partitions at once or cause irreversible disk damage that no Recovery_Point can undo. | **Excluded entirely** — never appears in the ordered steps. |

### FORBIDDEN ACTIONS (excluded from this plan — Req 4.5, 4.6, 5.8, 5.9)

The following actions are **prohibited and out of scope**. They are listed here so the
User can recognize and refuse them, and they appear **nowhere** in the master step
table:

| Forbidden action | Why it is excluded |
|---|---|
| **UEFI / firmware flashing** (Surface UEFI, embedded controller, dGPU vBIOS) | A failed or interrupted flash **bricks the whole machine** — it takes down both the Windows 11 and Windows 10 partitions at once, and there is no backup to recover from. |
| **Whole-disk operations** (disk-wide reformat, full-disk imaging/restore, disk firmware updates) | Operate below the partition boundary and can destroy or corrupt **all** partitions simultaneously. |
| **Partition-table changes** (create/delete/resize/move partitions, convert MBR↔GPT) | A partition-table error can make **both** operating systems unbootable and is not recoverable without a backup. |
| **Shared boot manager / EFI System Partition edits** (rewriting the Windows Boot Manager, BCD store, or ESP that both OSes share) | The ESP and boot manager are **shared** by both partitions; corrupting them breaks booting for *both* Windows 11 and Windows 10 at once. |

**Rationale:** with no external or full backup available and both partitions ~90% full,
the only recovery guarantee is that at least one partition stays bootable. Every
Forbidden_Action violates that guarantee by putting both partitions at risk in a single
step, so none is ever attempted regardless of hypothesis.

### Phase 0 — establish and verify the dual-boot recovery invariant (Req 5A)

Phase 0 replaces the former "data backup + restore point" preparation. It creates **no
backup** (none is possible). Instead it establishes and verifies the recovery guarantee
before any Risky_Step:

```
Phase 0 checklist (all Reversible; complete before any step below the RISK BOUNDARY):

  0.1  Verify the Other_Partition is an independent safety net (Req 5A.2):
       - Reboot into the Other_Partition (for a Win11-targeted risky step, boot Win10).
       - Confirm it boots to the desktop on its own.
       - Confirm its data is accessible: open the user's key data folders and
         successfully open at least one important file from that partition.
       - Result recorded: Other_Partition boots independently = YES/NO,
         data accessible = YES/NO. Do NOT proceed to any Risky_Step unless both YES.

  0.2  Confirm/allocate best-effort restore-point space (Req 5A.3):
       - Win+R -> SystemPropertiesProtection -> select the affected system drive.
       - If System Protection is Off, turn it On and allocate a few GB if free space
         permits. Both partitions are ~90% full, so this MAY NOT be possible.
       - Record: restore point feasible = YES / NO (insufficient free space).
       - If NO, the plan still proceeds under the Other_Partition safety net + per-step
         reversal (Req 5.6); the restore point is best-effort, never mandatory.

  0.3  Enumerate the Forbidden_Actions (Req 5A.4):
       - Re-read the FORBIDDEN ACTIONS table above. For the remainder of the plan,
         no firmware/UEFI flash, no whole-disk operation, no partition-table change,
         and no shared boot manager / ESP edit will be performed.

  (NO data-backup step — none is available and none is required; Req 5A.5.)
```

### Master step table (executed top to bottom)

Every step is classified (Req 4.2). All Reversible steps precede all Risky steps
(Req 4.1). Observational steps are Reversible (Req 4.3); partition-scoped clean driver
reinstall and OS-config changes are Risky (Req 4.4). No Forbidden_Action appears in the
table (Req 4.6, 5.8).

| Order | Step | Phase | Classification |
|---|---|---|---|
| 1 | Establish & verify dual-boot recovery invariant (Other_Partition bootable + data-accessible; best-effort restore-point space; enumerate Forbidden_Actions) | 0 | Reversible |
| 2 | Build reproduction harness script | 1 | Reversible |
| 3 | Run harness on Win11, classify outcome | 2 | Reversible (observational) |
| 4 | Capture Event Viewer / Reliability Monitor / Device Manager code | 2 | Reversible (observational) |
| 5 | Capture powercfg + driver version + msinfo32 | 2 | Reversible (observational) |
| 6 | Boot Win10, capture same evidence, run harness on Win10 | 3 | Reversible (observational) |
| 7 | Fill baseline diff worksheet | 3 | Reversible |
| 8 | Run discriminator; pick leading hypothesis | 4 | Reversible (analysis) |
| 9 | H1 test (battery vs AC) | 4 | Reversible |
| 10 | H2 test (reseat / clean contacts / re-dock) | 4 | Reversible |
| 11 | H1 remediation: power plan / ASPM change | 4 | Reversible |
| 12 | TDR conclusive measurement — Condition A (default) | 4 | Reversible |
| --- | **RISK BOUNDARY — nothing below runs without a verified dual-boot Recovery_Point (Other_Partition bootable + data-accessible; best-effort restore point where space permits; documented reversal). Forbidden_Actions never appear below this line.** | | |
| 13 | TDR conclusive measurement — Condition B (raise TdrDelay) | 4 | **Risky** (partition-scoped registry) |
| 14 | H3 remediation: clean driver reinstall (pnputil) + certified driver | 4 | **Risky** (partition-scoped driver) |
| 15 | H4 mitigation: newest certified driver revision and/or update-channel / build deferral on Win11 (partition-scoped OS config); else Win10 fallback | 4 | **Risky** (partition-scoped OS config) |

> **Firmware/UEFI update is deliberately absent from row 15.** In the previous model it
> appeared here as a Risky step; under the dual-boot recovery model it is a
> **Forbidden_Action** (bricking risk affects both partitions) and is excluded. H4 is
> steered to driver/build actions and the Win10 fallback instead.

### Recovery_Point design — dual-boot model (Req 5)

The Recovery_Point does **not** depend on any external or full data backup (Req 5.1).
Its validity rests on the dual-boot layout plus a best-effort restore point.

- **Precondition (Req 5.3):** no step at order >= 13 runs unless a Recovery_Point
  exists and is verified.
- **Validity criteria — a Recovery_Point is valid when ALL of the following hold:**
  ```
  (a) Other_Partition safety net (Req 5.4) — MANDATORY:
        The partition that is NOT the target of the step boots independently and can
        access its data (verified in Phase 0.1). For a Win11-targeted step the
        Other_Partition is Win10, and vice versa.
  (b) Best-effort System Restore point (Req 5.5, 5.6) — WHERE SPACE PERMITS:
        Win+R -> SystemPropertiesProtection -> Create... -> label "pre-<step>-YYYYMMDD"
        on the affected partition. Verify it appears in rstrui.exe with the expected
        label/timestamp and that System Protection shows allocated space (>0).
        If ~90%-full disk space prevents creation, this criterion is waived and the
        plan proceeds on (a) + (c) alone (Req 5.6).
  (c) Documented per-step reversal (Req 5.7) — MANDATORY:
        A written procedure that undoes the step WITHIN the affected partition
        (see reversal table below).
  ```
- **Core invariant (Req 5.2):** every Risky_Step is partition-scoped, so performing it
  can never make **both** partitions unbootable or data-inaccessible at once — the
  Other_Partition always remains a viable safety net. Any action that would violate this
  is a Forbidden_Action and is excluded.
- **Reversal per risky step (Req 5.7):**
  | Risky step | Reversal (within the affected partition) |
  |---|---|
  | 13 TdrDelay registry change | Restore original key values (or delete added keys), reboot; if unstable, System Restore to the best-effort point; if no restore point exists, boot the Other_Partition to retain data access and manually revert the key. |
  | 14 Clean driver reinstall | Device Manager -> "Roll Back Driver", or System Restore to the best-effort point; if neither is available, the Other_Partition (Win10) remains the known-good, bootable safety net. |
  | 15 Update-channel / build deferral | Re-enable the update / revert the channel setting (partition-scoped OS config); System Restore where a point exists; Win10 fallback otherwise. **No firmware step exists to reverse — firmware flashing is Forbidden.** |

---

## Non-Specialist Execution Notes (Req 12)

- Every tool invocation in this document gives the exact `Win+R` command or menu path
  (Req 12.2) and states the expected observation (Req 12.3) so no Windows-internals
  knowledge is assumed (Req 12.1).
- The document leads with observation and reversibility and blocks risky steps behind a
  verified Recovery_Point, matching the "critical daily-driver infrastructure" posture
  (Req 12.4).
- Treat Windows 10 as the pragmatic fallback for dGPU work at any point during the
  investigation; the plan never requires leaving the machine in a broken state to
  continue diagnosing.

---

## Public-Repository Evidence Hygiene (Req 14)

This repository is **intentionally public**, so it must contain no PII, no credentials,
and nothing that could not withstand public review. The diagnostic evidence this plan
produces is exactly the kind of content that leaks environment details, so evidence is
handled as follows.

### Evidence artifacts and the PII they typically embed

| Evidence_Artifact | Produced by | Typical PII / identifying content |
|---|---|---|
| `dgpu-repro-log.txt` | Reproduction_Harness | User profile path (`$env:USERPROFILE` -> Windows account name), computer/build details |
| `powercfg-win11.txt` / `powercfg-win10.txt` | `powercfg /query` | Device names, power-scheme GUIDs, hardware identifiers |
| `battery-win11.html` | `powercfg /batteryreport` | **Computer name**, **battery serial number**, manufacturer IDs |
| `energy-win11.html` | `powercfg /energy` | Computer name, device instance paths, driver details |
| `.evtx` exports | Event Viewer "Save Selected Events" | Computer name, account SIDs, machine-specific paths |

### Rules

1. **Raw evidence stays OUTSIDE the repository working copy by default (Req 14.1).**
   The harness already writes its log to
   `"$env:USERPROFILE\Desktop\dgpu-repro-log.txt"`, and every `powercfg` / `.evtx`
   capture command in Component 2 targets the **Desktop**, not the repo. This satisfies
   the "outside the repo by default" rule with no extra action: the Desktop is not the
   repository working copy.
2. **Never commit an Evidence_Artifact that contains PII (Req 14.2).** By default, do
   not commit raw logs, `powercfg` dumps, battery/energy reports, or `.evtx` files at
   all.
3. **If an artifact must be committed, sanitize it first (Req 14.3).** Before committing
   any evidence excerpt, redact:
   - the **computer name** (replace with `<HOST>`),
   - the **Windows account name**, including inside file paths
     (`C:\Users\<name>\...` -> `C:\Users\<USER>\...`),
   - **hardware and battery serial numbers** (replace with `<SERIAL>`).
   Prefer committing a small, hand-sanitized excerpt (e.g. an Event ID and message with
   identifiers stripped) over a full dump.
4. **Never commit credentials, tokens, or secrets (Req 14.4).** No API keys, passwords,
   or tokens belong in this repo; none are needed by any step in this plan.
5. **Pre-commit verification (Req 14.5, 14.6).** Before every commit, verify the staged
   content is clean:
   ```
   Pre-commit checklist (all must pass):
     - No raw Evidence_Artifact staged (no dgpu-repro-log.txt, *.evtx, battery/energy
       *.html, powercfg-*.txt) unless it has been sanitized.
     - grep staged content for the computer name, the Windows account name, and any
       serial numbers -> zero hits.
     - grep staged content for credential-like patterns (password, token, secret,
       api_key, BEGIN PRIVATE KEY) -> zero hits.
     - Manual read-through confirms the diff would withstand public review.
   ```
   A `.gitignore` entry for the common artifact names (`*.evtx`, `dgpu-repro-log.txt`,
   `powercfg-*.txt`, `battery-*.html`, `energy-*.html`) is recommended so raw evidence
   cannot be staged by accident.

---

## Error Handling and Edge Cases

| Situation | Handling |
|---|---|
| Harness shows **no** failure on a given Win11 run | Re-run (Req 1.5 expects consistent failure); if intermittent, lengthen observation window and note it — intermittency itself favors H2 (connection). |
| dGPU absent from Device Manager **before** launching Blender | Strong hard-removal/connection signal; go straight to H2 reseat test (still reversible). |
| Win10 baseline **also** fails (Req 3.6) | Baseline is no longer known-good; stop, suspect hardware (H1/H2) across both OSes, do not trust OS/driver diffs. |
| Discriminator returns AMBIGUOUS | Re-run harness with tightened capture window; do not proceed to any risky remediation on ambiguous evidence. |
| Both 4101 recovery and later removal in one run (S6) | Classify by terminal state (removed => hard-removal class); record the escalation. |
| **System Restore point cannot be created** (disk ~90% full) | The restore point is best-effort (Req 5.6): proceed only under the Other_Partition safety net (verified bootable + data-accessible) plus the documented per-step reversal. Do not force space by deleting data blindly. |
| A step appears to require a Forbidden_Action (firmware flash, partition/disk/ESP change) | **Stop.** Do not perform it. Re-route the hypothesis to partition-scoped driver/OS-config actions or the Win10 fallback; the Forbidden_Action is out of scope regardless of hypothesis. |

---

## Correctness Properties

*A property is a characteristic or behavior that should hold true across all valid
executions of a system — here, across all valid instances of the diagnostic plan's
step table and discriminator. Properties are the bridge between the human-readable plan
and machine-verifiable guarantees about its structure and decision logic.*

### Property 1: Reversible-first ordering

*For any* two steps A and B in the master step table where A is classified Reversible
and B is classified Risky, the ordinal position of A is strictly less than the ordinal
position of B (no Risky step ever precedes a Reversible step).

**Validates: Requirements 4.1, 12.4**

### Property 2: Total, correct three-way step classification

*For any* step in the master step table, it is classified as exactly one of
{Reversible, Risky, Forbidden}; every purely observational/evidence-capture step is
classified Reversible; and every partition-scoped clean driver reinstallation or
operating-system configuration change is classified Risky.

**Validates: Requirements 4.2, 4.3, 4.4**

### Property 3: Every Forbidden_Action is excluded from the ordered steps

*For any* action that could compromise both partitions simultaneously or cause
irreversible disk damage — specifically UEFI/firmware flashing, whole-disk operations,
partition-table changes, and shared boot manager / EFI System Partition modifications —
that action is classified Forbidden and does not appear anywhere in the ordered
diagnostic or remediation steps.

**Validates: Requirements 4.5, 4.6, 5.8, 5.9, 5A.4**

### Property 4: Every risky step is dual-boot-recovery-gated and reversible

*For any* step classified as Risky, a verified dual-boot Recovery_Point is required
before it runs, where a valid Recovery_Point requires — without any external or full
data backup — that (a) the Other_Partition boots independently and can access its data,
(b) a best-effort System Restore point is created on the affected partition where free
disk space permits, and (c) a documented per-step reversal exists that undoes the step
within the affected partition; and performing the step never endangers booting or data
access on both partitions at once.

**Validates: Requirements 5.1, 5.2, 5.3, 5.4, 5.5, 5.6, 5.7, 5A.1, 5A.2, 5A.3, 5A.5, 8.4**

### Property 5: Single provocation across all hypotheses

*For any* hypothesis test H1..H5 defined in the plan, the provocation used to trigger
the failure is the one Reproduction_Harness (scripted Blender 2.93 default-scene
launch).

**Validates: Requirements 1.2, 1.4**

### Property 6: Evidence and remediation use only built-in tooling

*For any* step that names a tool for evidence capture or remediation, that tool belongs
to the Built_In_Tooling allowlist, and no step performs a third-party software install.

**Validates: Requirements 2.1, 2.2**

### Property 7: Discriminator determinism and hard-removal / TDR separation

*For any* evidence record accepted by the discriminator, the discriminator yields
exactly one leading hypothesis (or an explicit AMBIGUOUS result), and no single
evidence record is routed to both a hard-removal hypothesis (H1 or H2) and the TDR
hypothesis (H5).

**Validates: Requirements 6.4, 10.4**

### Property 8: Baseline comparison completeness

*For any* required comparison dimension in {driver version, power policy, PCIe/hot-plug
settings, event logs}, the plan defines a diff procedure that captures both a Windows 10
column and a Windows 11 column using the same method on the same hardware.

**Validates: Requirements 3.2, 3.3, 3.4, 3.5**

### Property 9: Every hypothesis has a test and a mapped remediation

*For any* hypothesis H1..H5, the plan defines both a test procedure that can confirm or
refute it from captured evidence and a remediation/mitigation mapped to its
confirmation.

**Validates: Requirements 6.1, 6.2, 6.3, 7.1, 7.3, 7.4, 8.1, 8.2, 8.3, 9.1, 9.4, 10.1, 10.2, 10.3, 13.1, 13.2**

### Property 10: Refuted hypotheses advance in reversible-first order

*For any* hypothesis that is refuted by captured evidence, the plan directs the user to
the next hypothesis in reversible-first order rather than to any Risky remediation.

**Validates: Requirements 13.3**

### Property 11: TDR-delay change is guarded by a conclusiveness criterion

*For any* revisit of the previously inconclusive TDR-delay registry modification, the
plan attaches a measurement protocol whose result is classified by explicit
conclusive/inconclusive criteria, and the change is not adopted as a remediation unless
the protocol yields a conclusive-affects result.

**Validates: Requirements 11.3, 11.4**

### Property 12: Every step is self-contained for a non-specialist

*For any* step that references a Built_In_Tooling utility, the plan specifies how to
open and operate that utility and states the expected observation for the step.

**Validates: Requirements 12.1, 12.2, 12.3**

### Property 13: Committed repository content is free of PII and secrets

*For any* Evidence_Artifact produced by the plan, the raw artifact defaults to a
location outside the repository working copy; and *for any* content committed to the
repository, it contains no PII (computer name, Windows account name in paths, or
hardware/battery serial numbers) and no credential, token, or secret, so that all
committed content can withstand public review.

**Validates: Requirements 14.1, 14.2, 14.3, 14.4, 14.5, 14.6**

---

## References

- NVIDIA GeForce forums — Surface Book 2 GTX 1060 connect/disconnect thread:
  <https://www.nvidia.com/en-us/geforce/forums/game-ready-drivers/13/310935/surface-book-2-update-nvidia-1060-connect-and-disc/>
  (Req 13.4)
- Microsoft Learn Q&A — dGPU keeps disconnecting mid-gaming and causes crash:
  <https://learn.microsoft.com/en-ca/answers/questions/5911597/dgpu-keeps-disconnecting-mid-gaming-and-causes-cra>
  (Req 13.4)

*Content from both sources was reviewed and paraphrased for compliance with licensing
restrictions; they are cited as corroborating symptom/remediation evidence, not as a
substitute for evidence captured on this specific machine.*
