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

    # Optional path to a heavy .blend file to open instead of the default scene.
    # Rationale: the DRIVER_POWER_STATE_FAILURE (0x9F) BSOD was observed only when
    # Blender opened a complex scene, not the lightweight default startup. Passing a
    # heavy file stresses the dGPU harder and provokes the power-state failure path.
    [string] $BlendFile,

    # Observation window in seconds. 60s minimum recommended — heavy scenes with
    # rendered viewport may take longer to trigger the power-state failure.
    [int] $ObservationSeconds = 60,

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

# --- 1b. Power source detection (AC vs battery) ------------------------------------
$powerStatus = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1
$onAC = if ($powerStatus -and $powerStatus.BatteryStatus -eq 2) { $true }
        elseif ($powerStatus -and $powerStatus.BatteryStatus -eq 1) { $false }
        else { $null }
$powerLabel = if ($onAC -eq $true) { 'AC (plugged in)' }
              elseif ($onAC -eq $false) { 'BATTERY (unplugged)' }
              else { 'UNKNOWN' }
Note "Power source: $powerLabel"
if ($onAC -eq $false) {
    Note "*** WARNING: Running on battery. Sustained dGPU load may deplete the base battery and trigger a power-state crash. ***"
}

# Log initial battery levels
$initBatteries = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue
foreach ($bat in $initBatteries) {
    Note ("Initial battery '$($bat.Name)': $($bat.EstimatedChargeRemaining)%% (status=$($bat.BatteryStatus))")
}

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

# --- 4. Launch Blender (default scene or a specified .blend file) ----------------
# If -BlendFile is provided and exists, pass it as an argument so Blender opens that
# scene. Otherwise, no file argument => Blender opens its default startup scene.
# -PassThru gives us the process object so we can detect a crash/exit.
#
# GPU stress: we write a small Python script to a temp file that switches every
# 3D Viewport to RENDERED shading mode after the file loads. This forces Blender's
# Eevee (or Cycles, if configured) to continuously render the viewport — far more
# demanding than the default solid shading and more representative of real workloads
# that trigger the BSOD. Using a temp .py file avoids argument-escaping issues with
# --python-expr and multi-line code.

$renderScriptPath = Join-Path $env:TEMP 'dgpu_harness_rendered_mode.py'
@"
import bpy, time
# Small delay to let the UI initialize after file load
time.sleep(3)
# Switch all 3D viewports to rendered shading mode
for window in bpy.context.window_manager.windows:
    for area in window.screen.areas:
        if area.type == 'VIEW_3D':
            for space in area.spaces:
                if space.type == 'VIEW_3D':
                    space.shading.type = 'RENDERED'
print('HARNESS: All viewports set to RENDERED shading mode.')
"@ | Set-Content -Path $renderScriptPath -Encoding UTF8

if ($BlendFile) {
    if (-not (Test-Path $BlendFile)) {
        Note "OUTCOME: HARNESS ERROR — BlendFile not found: '$BlendFile'."
        Note "=== RUN END ==="
        return
    }
    Note "BlendFile: $BlendFile (heavy scene + rendered viewport mode)"
    try {
        $blenderArgs = "`"$BlendFile`" --python `"$renderScriptPath`""
        $proc = Start-Process -FilePath $BlenderPath -ArgumentList $blenderArgs -PassThru -ErrorAction Stop
    } catch {
        Note "OUTCOME: HARNESS ERROR — failed to launch Blender: $($_.Exception.Message)"
        Note "=== RUN END ==="
        return
    }
    Note "Blender launched with heavy scene + RENDERED viewport (PID $($proc.Id)). Observing for $ObservationSeconds s..."
} else {
    try {
        $blenderArgs = "--python `"$renderScriptPath`""
        $proc = Start-Process -FilePath $BlenderPath -ArgumentList $blenderArgs -PassThru -ErrorAction Stop
    } catch {
        Note "OUTCOME: HARNESS ERROR — failed to launch Blender: $($_.Exception.Message)"
        Note "=== RUN END ==="
        return
    }
    Note "Blender launched with default scene + RENDERED viewport (PID $($proc.Id)). Observing for $ObservationSeconds s..."
}

# --- 5. Active observation window with battery SOC monitoring -----------------------
# Instead of a blind sleep, we poll battery state every 10 seconds during the window.
# The Surface Book 2 has two batteries: one in the tablet (clipboard) and one in the
# base (where the dGPU lives). A critical SOC drop in the base battery is the key
# signal for H1 (power delivery under sustained load).
Note "Monitoring battery SOC every 10s during observation window..."

$pollInterval = 10
$elapsed = 0
$socReadings = @()

while ($elapsed -lt $ObservationSeconds) {
    Start-Sleep -Seconds $pollInterval
    $elapsed += $pollInterval

    # Check if Blender crashed during the interval
    if ($proc.HasExited) {
        Note "Blender exited at ~${elapsed}s into observation (exit code $($proc.ExitCode))."
        break
    }

    # Poll battery state
    $batteries = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue
    $reading = @()
    foreach ($bat in $batteries) {
        $reading += [PSCustomObject]@{
            Name   = $bat.Name
            Charge = $bat.EstimatedChargeRemaining
            Status = $bat.BatteryStatus  # 1=discharging, 2=AC, 3=charged, 4=low, 5=critical
        }
        $statusLabel = switch ([int]$bat.BatteryStatus) {
            1 { 'Discharging' }
            2 { 'AC/Charging' }
            3 { 'Fully Charged' }
            4 { 'LOW' }
            5 { 'CRITICAL' }
            default { "Unknown($($bat.BatteryStatus))" }
        }
        # Only log if discharging or abnormal
        if ($bat.BatteryStatus -ne 2 -or $elapsed -eq $pollInterval -or $elapsed -ge ($ObservationSeconds - $pollInterval)) {
            Note ("  [${elapsed}s] Battery '$($bat.Name)': ${statusLabel} @ $($bat.EstimatedChargeRemaining)%%")
        }
        # Alert on critical SOC
        if ($bat.BatteryStatus -eq 5 -or ($bat.EstimatedChargeRemaining -and $bat.EstimatedChargeRemaining -le 10)) {
            Note "  *** CRITICAL SOC WARNING: '$($bat.Name)' at $($bat.EstimatedChargeRemaining)%% — dGPU power starvation likely imminent ***"
        }
    }
    $socReadings += [PSCustomObject]@{ ElapsedSec = $elapsed; Batteries = $reading }

    # Also check dGPU is still present mid-observation
    $midGpu = Get-DgpuState
    if (-not $midGpu.Present -or $midGpu.ConfigErrorCode -ne 0) {
        Note "  *** dGPU fault detected at ~${elapsed}s: present=$($midGpu.Present) errorCode=$($midGpu.ConfigErrorCode) ***"
        break
    }
}

# Log final SOC summary
if ($socReadings.Count -gt 0) {
    $firstReading = $socReadings[0].Batteries
    $lastReading = $socReadings[-1].Batteries
    for ($i = 0; $i -lt $firstReading.Count; $i++) {
        $startCharge = $firstReading[$i].Charge
        $endCharge = $lastReading[$i].Charge
        $delta = if ($startCharge -and $endCharge) { $startCharge - $endCharge } else { 'n/a' }
        Note ("SOC summary '$($firstReading[$i].Name)': start=${startCharge}%% end=${endCharge}%% delta=${delta}%%")
    }
}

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
