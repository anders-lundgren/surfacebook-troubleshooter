# Diagnostic Scripts

This spec ships two scripts in `scripts/`:

| Script | Purpose |
|--------|---------|
| `diagnose.ps1` | **Multi-phase automated diagnostic** — the primary workflow. Collects evidence, provokes the failure, compares across OSes, ranks hypotheses, and applies remediation. State persists to `reports/diagnostic-state.json` for resumption after BSOD or OS switch. |
| `repro-harness.ps1` | **Standalone provocation** — a simpler script that just launches Blender and records the outcome. Useful for quick one-off tests. |

## The automated workflow: `diagnose.ps1`

### Quick start

```powershell
# Elevated PowerShell, from the repo root:
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
.\scripts\diagnose.ps1
```

The script auto-detects the OS (Win10 vs Win11) and auto-advances through phases.
State is saved after every step, so it survives BSODs, reboots, and OS switches.

### Phases

| # | Phase | What it does | Requires |
|---|-------|--------------|----------|
| 1 | COLLECT | Gathers OS build, dGPU driver version, ASPM setting, power plan, battery health. Runs `powercfg /energy`. | Elevated shell |
| 2 | PROVOKE | Launches Blender (default or heavy scene), observes dGPU state for 30s, classifies outcome. | Blender installed |
| 3 | COMPARE | Diffs Win11 vs Win10 data across all collected dimensions. | Both OSes collected |
| 4 | DIAGNOSE | Applies discriminator logic, scores hypotheses H1-H5, recommends next action. | Comparison done |
| 5 | REMEDIATE | Applies the ASPM fix (reversible, user-gated). Records reversal command. | Diagnosis points to H1 |

### Usage examples

```powershell
.\scripts\diagnose.ps1                                    # Auto-advance
.\scripts\diagnose.ps1 -Phase COLLECT                     # Force re-collect
.\scripts\diagnose.ps1 -Phase PROVOKE -BlendFile "D:\Dev\Downloads\Rescan_Neon-Sign_Tutorial.blend"
.\scripts\diagnose.ps1 -Phase COMPARE                     # Diff the two OSes
.\scripts\diagnose.ps1 -Phase REMEDIATE                   # Apply ASPM fix
.\scripts\diagnose.ps1 -ShowState                         # View current progress
.\scripts\diagnose.ps1 -Reset                             # Clear state, start fresh
```

### Cross-OS workflow

The script is designed to be run on **both** partitions:

1. **On Win11:** `.\scripts\diagnose.ps1` — collects Win11 data, then prompts you to switch.
2. **Reboot into Win10.**
3. **On Win10:** `.\scripts\diagnose.ps1` — collects Win10 data, then auto-runs COMPARE and DIAGNOSE.
4. **Back on Win11:** `.\scripts\diagnose.ps1 -Phase REMEDIATE` — applies the fix.
5. **Test:** `.\scripts\diagnose.ps1 -Phase PROVOKE -BlendFile "..."` — verify fix worked.

### BSOD recovery

If the machine BSODs during PROVOKE, the state file records the provocation as
`IN_PROGRESS`. On the next run, the script detects this and automatically classifies
the outcome as `BSOD_POWER_STATE_FAILURE` — no data is lost.

### State file

All state persists to `reports/diagnostic-state.json` (gitignored). This enables:
- Cross-OS comparison without manual data copying
- Resumption after crashes
- Audit trail of what was tested and when

---

# Reproduction Harness — `repro-harness.ps1`

> **Task 2.1 artifact** for the *surface-book-2-dgpu-disconnect* spec (design Component 1).
> This is the **single provocation** used to test every hypothesis (Req 1.2, Property 4).
> It installs nothing (Req 2.2), needs no interaction beyond starting it (Req 1.4), and
> writes a timestamped log with `RUN START` / `RUN END` markers and an `OUTCOME:` line
> to your Desktop (Req 1.1).

## What this script does (plain English)

1. Timestamps the start of the run.
2. Finds your Blender 2.93 install automatically (or uses a path you pass in).
3. Records the Windows build and the NVIDIA dGPU driver version.
4. Records the dGPU's presence/status **before** launch (the baseline).
5. Launches Blender 2.93 with its **default scene** (no file, no add-ons, no interaction).
6. Waits a fixed **30-second observation window** — the crash is reported within seconds.
7. **Re-queries the dGPU** via `Win32_VideoController` after the window and compares it to
   the baseline. This is the key enhancement: it lets the log *hint* at whether you hit a
   **hard removal** (device vanished / errored) or a **TDR recover** (device still present
   but Blender died) — the central split in the discriminator (design Component 3).
8. Writes an `OUTCOME:` line plus a `CLASSIFICATION HINT:` line, then `RUN END`.

> ⚠️ The hint is only a *hint*. The authoritative classification still comes from Event
> Viewer (Display 4101 vs Kernel-PnP removal / WHEA / Kernel-Power 41) captured in
> Phase 2 (task 3.2). This script narrows it down so you know where to look first.

## How to run it (non-specialist steps)

1. **Open an elevated PowerShell.** Press `Win`, type `powershell`, then choose
   **Run as administrator** (click **Yes** on the prompt). Elevation is needed so the
   later evidence-capture steps (`powercfg`, `pnputil`) work from the same window.
2. **Allow the script to run for this session only** (does not weaken your machine
   permanently):
   ```powershell
   Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
   ```
3. **Navigate to the repo and run it:**
   ```powershell
   cd D:\Dev\surfacebook-troubleshooter
   .\scripts\repro-harness.ps1
   ```
   - If Blender is installed somewhere non-standard, pass the path explicitly:
     ```powershell
     .\scripts\repro-harness.ps1 -BlenderPath "D:\Apps\Blender 2.93\blender.exe"
     ```
   - To stress-test with a **heavy .blend file** (recommended — the
     DRIVER_POWER_STATE_FAILURE BSOD was observed only when opening a complex scene):
     ```powershell
     .\scripts\repro-harness.ps1 -BlendFile "D:\Dev\Downloads\Rescan_Neon-Sign_Tutorial.blend"
     ```
4. **Read the result.** Open `dgpu-repro-log.txt` on your Desktop. Each run appends a
   block between `=== RUN START ===` and `=== RUN END ===` with an `OUTCOME:` and a
   `CLASSIFICATION HINT:` line.

To satisfy Req 1.5 (consistent, repeatable failure), run it a few times — every pre-remediation
run on Windows 11 is expected to produce a Disconnection_Event.

## The script

The canonical script lives at **`scripts/repro-harness.ps1`** in the repository root.
Refer to it directly rather than copying — this avoids drift between the spec and the
running code.

### Parameters

| Parameter | Type | Default | Description |
|---|---|---|---|
| `-BlenderPath` | string | (auto-detected) | Explicit path to `blender.exe` if not in a standard location. |
| `-BlendFile` | string | (none — default scene) | Path to a heavy `.blend` file. Stresses the dGPU harder; recommended for provoking the DRIVER_POWER_STATE_FAILURE BSOD observed under load. |
| `-ObservationSeconds` | int | 30 | How long to wait after launch before checking dGPU state. |
| `-LogPath` | string | `$env:USERPROFILE\Desktop\dgpu-repro-log.txt` | Where the timestamped log is appended. |

### Why `-BlendFile` exists

During Win11 rerun testing (2026-07-10), the default scene launched successfully on the
second run. Only when a heavy `.blend` file (`Rescan_Neon-Sign_Tutorial.blend`) was opened
did the machine BSOD with **DRIVER_POWER_STATE_FAILURE (stop code 0x9F)**. This indicates
the failure may require sustained GPU load beyond what the default scene provides. Passing
`-BlendFile` reproduces the heavier workload path deterministically.

## How the log maps to the discriminator

| Log line you see | Discriminator class | Where to look next |
|---|---|---|
| `dGPU ABSENT after run` | Hard removal → **H1 / H2** | Kernel-PnP 219, WHEA 17/18, Kernel-Power 41 |
| `error code 43 / 10` (present) | Hard fault → **H1 / H2 / driver** | `devmgmt.msc` code + nvlddmkm events |
| `error code 31` (present) | Driver load → **H3** | driver INF / publisher diff vs Win10 |
| `Blender crashed … dGPU stayed present` | **H5 (TDR)** | Display Event ID **4101** in run window |
| `No Disconnection_Event` | none | re-run on Win11; expected on Win10 baseline |

## Notes / limits

- **Enhancement over the design draft:** the draft only checked whether the Blender
  process exited. This version additionally re-queries `Win32_VideoController` after the
  window and diffs it against a pre-launch baseline, so the log itself hints at hard
  removal vs TDR recover and tells you which Event Viewer IDs to check first.
- **Heavy-scene provocation (2026-07-10):** testing revealed that the default scene may
  not always trigger the failure. A DRIVER_POWER_STATE_FAILURE (0x9F) BSOD was observed
  only when a complex `.blend` file was loaded. Use `-BlendFile` for higher-confidence
  reproduction. This strengthens the H1 (power) hypothesis: the dGPU draws more power
  under a heavy scene, exceeding whatever threshold the Win11 power policy enforces.
- **Win10 baseline confirmed (2026-07-10):** 3 consecutive harness runs on Win10 (build
  19045, driver 31.0.15.3742) all returned `No Disconnection_Event`. The dGPU stayed
  healthy throughout, confirming Win10 as the known-good baseline (Req 3.6).
- **Reuse on Windows 10 (Req 3.6):** run the same script on the Win10 partition
  (pass `-BlenderPath` to the Win10 Blender install). Expect `No Disconnection_Event`
  so the baseline stays verified known-good.
- Dependency-free and reversible: the only side effects are launching Blender and
  appending to `dgpu-repro-log.txt`. It changes no drivers, firmware, or OS settings.
