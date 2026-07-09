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

1. **Save the script.** Copy the code block below into a plain-text file named
   `repro-harness.ps1` on your Desktop (Notepad is fine: *File → Save As →* set
   *Save as type* to *All Files* so it is not saved as `.txt`).
2. **Open an elevated PowerShell.** Press `Win`, type `powershell`, then choose
   **Run as administrator** (click **Yes** on the prompt). Elevation is needed so the
   later evidence-capture steps (`powercfg`, `pnputil`) work from the same window.
3. **Allow the script to run for this session only** (does not weaken your machine
   permanently):
   ```powershell
   Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
   ```
4. **Run it:**
   ```powershell
   cd $env:USERPROFILE\Desktop
   .\repro-harness.ps1
   ```
   - If Blender is installed somewhere non-standard, pass the path explicitly:
     ```powershell
     .\repro-harness.ps1 -BlenderPath "D:\Apps\Blender 2.93\blender.exe"
     ```
5. **Read the result.** Open `dgpu-repro-log.txt` on your Desktop. Each run appends a
   block between `=== RUN START ===` and `=== RUN END ===` with an `OUTCOME:` and a
   `CLASSIFICATION HINT:` line.

To satisfy Req 1.5 (consistent, repeatable failure), run it a few times — every pre-remediation
run on Windows 11 is expected to produce a Disconnection_Event.

## The script

```powershell
#Requires -Version 5.1
<#
    repro-harness.ps1 — Surface Book 2 dGPU disconnect reproduction harness
    -----------------------------------------------------------------------
    PURPOSE : Deterministically provoke the NVIDIA GTX 1060 disconnect by launching
              Blender 2.93 with its default scene, then record a timestamped outcome.
    SAFETY  : Installs nothing. Changes no drivers, firmware, or OS config.
              Read-only except for launching Blender and appending to a log file.
    RUN AS  : Elevated PowerShell (Run as administrator) on Windows 11.
    OUTPUT  : %USERPROFILE%\Desktop\dgpu-repro-log.txt  (appended, one block per run)

    This is the SINGLE provocation for every hypothesis (Req 1.2). Do not judge any
    hypothesis from a different trigger.
#>

[CmdletBinding()]
param(
    # Optional explicit path to blender.exe. If omitted, the script auto-detects 2.93.
    [string] $BlenderPath,

    # Observation window in seconds. The failure is reported within seconds; 30s is
    # a deliberate, deterministic margin (design Component 1).
    [int] $ObservationSeconds = 30,

    # Where to write the log. Defaults to the Desktop so a non-specialist can find it.
    [string] $LogPath = "$env:USERPROFILE\Desktop\dgpu-repro-log.txt"
)

# --- Logging helper: ISO-8601 timestamp, echoed to console AND appended to the log ---
function Note {
    param([string] $Message)
    $line = "{0}  {1}" -f ([DateTime]::Now.ToString('o')), $Message
    $line | Tee-Object -FilePath $LogPath -Append | Out-Null
    Write-Host $line
}

# --- Snapshot the NVIDIA dGPU state via built-in WMI (no third-party tools) ---------
# Returns an object describing presence, name, driver version, availability, and any
# Windows "config manager" error code (the numeric Device Manager code).
function Get-DgpuState {
    $gpu = Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue |
           Where-Object { $_.Name -match 'NVIDIA' } |
           Select-Object -First 1
    if ($null -eq $gpu) {
        return [pscustomobject]@{
            Present = $false; Name = '(NVIDIA dGPU ABSENT from Win32_VideoController)'
            DriverVersion = 'n/a'; Availability = 'n/a'; ConfigErrorCode = 'ABSENT'
        }
    }
    return [pscustomobject]@{
        Present         = $true
        Name            = $gpu.Name
        DriverVersion   = $gpu.DriverVersion
        Availability    = $gpu.Availability          # 3 = running/full power
        ConfigErrorCode = $gpu.ConfigManagerErrorCode # 0 = OK; 43/31/10/12 = fault codes
    }
}

Note "=== RUN START ==="

# --- 1. Environment: Windows build + driver version (Req 2.6 / 12.2) ----------------
$os = Get-CimInstance Win32_OperatingSystem
Note ("Windows build: {0} (build {1}) / {2}" -f $os.Version, $os.BuildNumber, [System.Environment]::OSVersion.VersionString)

# --- 2. Locate Blender 2.93 (auto-detect, then fall back to the -BlenderPath param) -
if (-not $BlenderPath) {
    $candidates = @(
        "C:\Program Files\Blender Foundation\Blender 2.93\blender.exe",
        "C:\Program Files (x86)\Blender Foundation\Blender 2.93\blender.exe",
        "$env:ProgramFiles\Blender Foundation\Blender 2.93\blender.exe",
        "$env:LOCALAPPDATA\Programs\Blender Foundation\Blender 2.93\blender.exe"
    )
    $BlenderPath = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1

    # Last resort: search common roots for any Blender 2.93 blender.exe.
    if (-not $BlenderPath) {
        $BlenderPath = Get-ChildItem -Path "C:\Program Files","C:\Program Files (x86)" `
                        -Filter blender.exe -Recurse -ErrorAction SilentlyContinue |
                        Where-Object { $_.FullName -match '2\.93' } |
                        Select-Object -ExpandProperty FullName -First 1
    }
}

if (-not $BlenderPath -or -not (Test-Path $BlenderPath)) {
    Note "OUTCOME: HARNESS ERROR — Blender 2.93 not found. Re-run with -BlenderPath 'C:\path\to\blender.exe'."
    Note "=== RUN END ==="
    return
}
Note "Blender path: $BlenderPath"

# --- 3. Baseline dGPU state BEFORE launch (the 'present-before' half of the transition) ---
$before = Get-DgpuState
Note ("dGPU BEFORE: present={0} name='{1}' driver={2} availability={3} errorCode={4}" -f `
        $before.Present, $before.Name, $before.DriverVersion, $before.Availability, $before.ConfigErrorCode)

# --- 4. Launch Blender with its default scene (no interaction) -----------------------
# No file argument => Blender opens its default startup scene. -PassThru gives us the
# process object so we can detect a crash/exit within the observation window.
try {
    $proc = Start-Process -FilePath $BlenderPath -PassThru -ErrorAction Stop
} catch {
    Note "OUTCOME: HARNESS ERROR — failed to launch Blender: $($_.Exception.Message)"
    Note "=== RUN END ==="
    return
}
Note "Blender launched with default scene (PID $($proc.Id)). Observing for $ObservationSeconds s..."

# --- 5. Deterministic observation window --------------------------------------------
Start-Sleep -Seconds $ObservationSeconds

# --- 6. Re-query dGPU AFTER the window (the 'absent/errored-after' half) -------------
$after       = Get-DgpuState
$blenderDied = $proc.HasExited
$exitCode    = if ($blenderDied) { $proc.ExitCode } else { 'n/a (still running)' }
Note ("dGPU AFTER:  present={0} name='{1}' driver={2} availability={3} errorCode={4}" -f `
        $after.Present, $after.Name, $after.DriverVersion, $after.Availability, $after.ConfigErrorCode)
Note ("Blender exited during window: {0} (exit code {1})" -f $blenderDied, $exitCode)

# --- 7. Outcome + classification HINT (design Components 1 & 3) ----------------------
# Deterministic hint that separates hard removal from TDR recover. Authoritative
# classification still comes from Event Viewer (Display 4101 vs Kernel-PnP/WHEA/Power).
$deviceGone    = (-not $after.Present) -or ($after.ConfigErrorCode -eq 'ABSENT')
$deviceErrored = ($after.ConfigErrorCode -ne 0) -and ($after.ConfigErrorCode -ne 'ABSENT')

if ($deviceGone) {
    Note "OUTCOME: Disconnection_Event — dGPU ABSENT after run (device removed)."
    Note "CLASSIFICATION HINT: HARD REMOVAL (suspect H1 power / H2 connection). Next: check Event Viewer for Kernel-PnP 219/removal, WHEA-Logger 17/18, Kernel-Power 41."
}
elseif ($deviceErrored) {
    Note ("OUTCOME: Disconnection_Event — dGPU present but reporting Device Manager error code {0}." -f $after.ConfigErrorCode)
    Note "CLASSIFICATION HINT: DEVICE FAULT (Code 43=post-fault, 31=driver load=H3, 10=start fail). Next: confirm the code in devmgmt.msc and check nvlddmkm errors."
}
elseif ($blenderDied) {
    Note "OUTCOME: Disconnection_Event — Blender crashed/exited while the dGPU stayed present."
    Note "CLASSIFICATION HINT: likely TDR RECOVER (H5). Next: check Event Viewer System log for Display Event ID 4101 in this run window."
}
else {
    Note "OUTCOME: No Disconnection_Event — Blender ran the full window and the dGPU stayed healthy."
    Note "CLASSIFICATION HINT: no failure this run. On Win11 pre-remediation this is unexpected (Req 1.5) — re-run; on Win10 this is the expected known-good baseline (Req 3.6)."
    if (-not $blenderDied) {
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        Note "Cleaned up: force-closed the still-running Blender process."
    }
}

# Ensure Blender is not left running after a crash-detection path either.
if (-not $proc.HasExited) {
    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
}

Note "=== RUN END ==="
```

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
- **Reuse on Windows 10 (Req 3.6):** run the same script on the Win10 partition
  (pass `-BlenderPath` to the Win10 Blender install). Expect `No Disconnection_Event`
  so the baseline stays verified known-good.
- Dependency-free and reversible: the only side effects are launching Blender and
  appending to `dgpu-repro-log.txt`. It changes no drivers, firmware, or OS settings.
