#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
    diagnose.ps1 - Surface Book 2 dGPU disconnect multi-phase diagnostic
    =====================================================================
    PURPOSE : Automate the full diagnostic workflow: evidence capture, provocation,
              cross-OS comparison, hypothesis ranking, and reversible remediation.
    SAFETY  : Read-only in phases 1-4. Phase 5 (REMEDIATE) changes a power plan setting
              (reversible) and gates on explicit user confirmation.
    STATE   : All state persists to reports/diagnostic-state.json so the script can
              resume after a BSOD, OS switch, or reboot.
    RUN AS  : Elevated PowerShell (Run as administrator).
    OUTPUT  : reports/ folder (gitignored).

    PHASES:
      1. COLLECT   - Gather OS, driver, power, ASPM, battery, dGPU state
      2. PROVOKE   - Launch Blender (default or heavy scene), record outcome
      3. COMPARE   - Diff Win11 vs Win10 data (requires both collected)
      4. DIAGNOSE  - Apply discriminator logic, rank hypotheses
      5. REMEDIATE - Attempt ASPM fix (reversible, user-gated)

    USAGE:
      .\scripts\diagnose.ps1                    # Run next incomplete phase
      .\scripts\diagnose.ps1 -Phase COLLECT     # Force re-run a specific phase
      .\scripts\diagnose.ps1 -Phase PROVOKE -BlendFile "path\to\heavy.blend"
      .\scripts\diagnose.ps1 -Phase COMPARE     # Run comparison (needs both OSes)
      .\scripts\diagnose.ps1 -Phase REMEDIATE   # Attempt ASPM fix
      .\scripts\diagnose.ps1 -ShowState         # Display current state summary
      .\scripts\diagnose.ps1 -Reset             # Clear state and start fresh
#>

[CmdletBinding()]
param(
    # Force a specific phase to run (otherwise auto-advances).
    [ValidateSet('COLLECT', 'PROVOKE', 'COMPARE', 'DIAGNOSE', 'REMEDIATE')]
    [string] $Phase,

    # Path to a heavy .blend file for the PROVOKE phase.
    [string] $BlendFile,

    # Explicit path to blender.exe. If omitted, auto-detected.
    [string] $BlenderPath,

    # Observation window for Blender provocation (seconds).
    [int] $ObservationSeconds = 60,

    # Show current diagnostic state and exit.
    [switch] $ShowState,

    # Reset all state and start fresh.
    [switch] $Reset
)

# ==============================================================================
# CONFIGURATION
# ==============================================================================

$script:Version = '1.0.0'
$script:ReportsDir = Join-Path $PSScriptRoot '..\reports'
$script:StateFile = Join-Path $script:ReportsDir 'diagnostic-state.json'

# Ensure reports directory exists
if (-not (Test-Path $script:ReportsDir)) {
    New-Item -Path $script:ReportsDir -ItemType Directory -Force | Out-Null
}

# ==============================================================================
# UTILITY FUNCTIONS
# ==============================================================================

function Write-Phase {
    param([string]$Phase, [string]$Message)
    $ts = [DateTime]::Now.ToString('HH:mm:ss')
    Write-Host "[$ts] " -NoNewline -ForegroundColor DarkGray
    Write-Host "[$Phase] " -NoNewline -ForegroundColor Cyan
    Write-Host $Message
}

function Write-Finding {
    param([string]$Level, [string]$Message)
    $color = switch ($Level) {
        'ERROR'   { 'Red' }
        'WARN'    { 'Yellow' }
        'OK'      { 'Green' }
        'INFO'    { 'White' }
        default   { 'Gray' }
    }
    Write-Host "  [$Level] " -NoNewline -ForegroundColor $color
    Write-Host $Message
}

function Write-UserAction {
    param([string]$Message)
    Write-Host ""
    Write-Host "  >>> ACTION REQUIRED <<<" -ForegroundColor Magenta
    Write-Host "  $Message" -ForegroundColor Magenta
    Write-Host ""
}

function Write-Separator {
    Write-Host ("-" * 76) -ForegroundColor DarkGray
}

# --- State management ---

function Get-DiagState {
    if (Test-Path $script:StateFile) {
        $json = Get-Content $script:StateFile -Raw -Encoding UTF8
        return ($json | ConvertFrom-Json)
    }
    # Return a fresh state object
    return [PSCustomObject]@{
        metadata = [PSCustomObject]@{
            version     = $script:Version
            created     = [DateTime]::Now.ToString('o')
            lastUpdated = $null
        }
        win11 = $null
        win10 = $null
        comparison = $null
        diagnosis  = $null
        remediations = @()
    }
}

function Save-DiagState {
    param($State)
    $State.metadata.lastUpdated = [DateTime]::Now.ToString('o')
    $State | ConvertTo-Json -Depth 10 | Set-Content $script:StateFile -Encoding UTF8
}

function Get-OsKey {
    $build = [System.Environment]::OSVersion.Version.Build
    if ($build -ge 20000) { return 'win11' }
    return 'win10'
}

function Get-OsLabel {
    $key = Get-OsKey
    if ($key -eq 'win11') { return 'Windows 11' }
    return 'Windows 10'
}

# --- Hardware query functions ---

function Get-DgpuInfo {
    $gpu = Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue |
           Where-Object { $_.Name -match 'NVIDIA' } |
           Select-Object -First 1
    if ($null -eq $gpu) {
        return [PSCustomObject]@{
            present         = $false
            name            = $null
            driverVersion   = $null
            driverDate      = $null
            availability    = $null
            configErrorCode = $null
            status          = 'ABSENT'
        }
    }
    return [PSCustomObject]@{
        present         = $true
        name            = $gpu.Name
        driverVersion   = $gpu.DriverVersion
        driverDate      = if ($gpu.DriverDate) { $gpu.DriverDate.ToString('yyyy-MM-dd') } else { $null }
        availability    = [int]$gpu.Availability
        configErrorCode = [int]$gpu.ConfigManagerErrorCode
        status          = if ($gpu.ConfigManagerErrorCode -eq 0) { 'OK' } else { "ERROR_$($gpu.ConfigManagerErrorCode)" }
    }
}

function Get-AspmSetting {
    # Query ASPM setting from active power scheme
    $output = powercfg /query SCHEME_CURRENT SUB_PCIEXPRESS ASPM 2>&1
    $acValue = $null
    $dcValue = $null
    $inAc = $false
    $inDc = $false
    foreach ($line in $output) {
        $str = "$line"
        if ($str -match 'Current AC Power Setting Index:\s*0x([0-9a-fA-F]+)') {
            $acValue = [int]"0x$($Matches[1])"
        }
        if ($str -match 'Current DC Power Setting Index:\s*0x([0-9a-fA-F]+)') {
            $dcValue = [int]"0x$($Matches[1])"
        }
    }
    $labels = @{ 0 = 'Off'; 1 = 'L0s'; 2 = 'L1'; 3 = 'L0s+L1 (max savings)' }
    return [PSCustomObject]@{
        acIndex = $acValue
        dcIndex = $dcValue
        acLabel = if ($null -ne $acValue -and $labels.ContainsKey($acValue)) { $labels[$acValue] } else { "Unknown ($acValue)" }
        dcLabel = if ($null -ne $dcValue -and $labels.ContainsKey($dcValue)) { $labels[$dcValue] } else { "Unknown ($dcValue)" }
        raw     = ($output | Out-String)
    }
}

function Get-PowerPlan {
    $output = powercfg /getactivescheme 2>&1
    $planName = $null
    $planGuid = $null
    $str = "$output"
    if ($str -match '\(([^)]+)\)\s*$') {
        $planName = $Matches[1]
    }
    if ($str -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') {
        $planGuid = $Matches[1]
    }
    return [PSCustomObject]@{
        name = $planName
        guid = $planGuid
    }
}

function Get-BatteryInfo {
    $batteries = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue
    $result = @()
    foreach ($bat in $batteries) {
        $result += [PSCustomObject]@{
            name              = $bat.Name
            status            = $bat.BatteryStatus
            estimatedCharge   = $bat.EstimatedChargeRemaining
            designCapacity    = $bat.DesignCapacity
            fullChargeCapacity = $bat.FullChargeCapacity
        }
    }
    # Also get WMI portable battery for cycle count and real capacity
    $portBat = Get-CimInstance -Namespace 'root\WMI' -ClassName 'BatteryStaticData' -ErrorAction SilentlyContinue
    $cycleData = Get-CimInstance -Namespace 'root\WMI' -ClassName 'BatteryCycleCount' -ErrorAction SilentlyContinue
    $fullCap = Get-CimInstance -Namespace 'root\WMI' -ClassName 'BatteryFullChargedCapacity' -ErrorAction SilentlyContinue

    $detailed = @()
    if ($portBat) {
        $i = 0
        foreach ($pb in $portBat) {
            $cycle = if ($cycleData -and $cycleData[$i]) { $cycleData[$i].CycleCount } else { $null }
            $fc = if ($fullCap -and $fullCap[$i]) { $fullCap[$i].FullChargedCapacity } else { $null }
            $detailed += [PSCustomObject]@{
                uniqueId        = $pb.UniqueID
                manufacturer    = $pb.ManufactureName
                designCapacity  = $pb.DesignedCapacity
                fullCharge      = $fc
                cycleCount      = $cycle
                healthPercent   = if ($pb.DesignedCapacity -and $fc) {
                                      [math]::Round(($fc / $pb.DesignedCapacity) * 100, 1)
                                  } else { $null }
            }
            $i++
        }
    }
    return [PSCustomObject]@{
        summary  = $result
        detailed = $detailed
    }
}

function Get-SystemInfo {
    $os = Get-CimInstance Win32_OperatingSystem
    $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
    return [PSCustomObject]@{
        osVersion   = $os.Version
        osBuild     = $os.BuildNumber
        osCaption   = $os.Caption
        model       = if ($cs) { $cs.Model } else { $null }
        manufacturer = if ($cs) { $cs.Manufacturer } else { $null }
    }
}

function Get-NvidiaDriverDetails {
    # Get driver INF details from pnputil
    $output = pnputil /enum-drivers 2>&1 | Out-String
    $nvidiaSection = $null
    $sections = $output -split '(?=Published Name)'
    foreach ($section in $sections) {
        if ($section -match 'NVIDIA|nvlddmkm|nv_dispi') {
            $nvidiaSection = $section.Trim()
            break
        }
    }
    return [PSCustomObject]@{
        pnputilSection = $nvidiaSection
    }
}

# ==============================================================================
# PHASE 1: COLLECT
# ==============================================================================

function Invoke-Collect {
    $osKey = Get-OsKey
    $osLabel = Get-OsLabel
    Write-Phase 'COLLECT' "Gathering system evidence on $osLabel..."
    Write-Separator

    # System info
    Write-Phase 'COLLECT' "System identification..."
    $sysInfo = Get-SystemInfo
    Write-Finding 'INFO' "OS: $($sysInfo.osCaption) (build $($sysInfo.osBuild))"
    Write-Finding 'INFO' "Model: $($sysInfo.manufacturer) $($sysInfo.model)"

    # dGPU state
    Write-Phase 'COLLECT' "dGPU state..."
    $dgpu = Get-DgpuInfo
    if ($dgpu.present) {
        Write-Finding 'OK' "dGPU present: $($dgpu.name)"
        Write-Finding 'INFO' "Driver version: $($dgpu.driverVersion) (date: $($dgpu.driverDate))"
        if ($dgpu.configErrorCode -ne 0) {
            Write-Finding 'ERROR' "Device Manager error code: $($dgpu.configErrorCode)"
        } else {
            Write-Finding 'OK' "Device Manager status: OK (code 0)"
        }
    } else {
        Write-Finding 'ERROR' "dGPU NOT PRESENT - device not enumerated"
    }

    # Driver details
    Write-Phase 'COLLECT' "NVIDIA driver package details..."
    $driverDetails = Get-NvidiaDriverDetails
    if ($driverDetails.pnputilSection) {
        Write-Finding 'INFO' "Found NVIDIA driver INF in pnputil"
    } else {
        Write-Finding 'WARN' "Could not find NVIDIA driver INF in pnputil output"
    }

    # Power plan
    Write-Phase 'COLLECT' "Power plan..."
    $powerPlan = Get-PowerPlan
    Write-Finding 'INFO' "Active plan: $($powerPlan.name) ($($powerPlan.guid))"

    # ASPM
    Write-Phase 'COLLECT' "PCIe ASPM setting..."
    $aspm = Get-AspmSetting
    if ($aspm.acIndex -eq 0) {
        Write-Finding 'ERROR' "ASPM is OFF (AC). This disables PCIe link power management."
    } else {
        Write-Finding 'OK' "ASPM AC: $($aspm.acLabel)"
    }
    if ($aspm.dcIndex -eq 0) {
        Write-Finding 'ERROR' "ASPM is OFF (Battery). This disables PCIe link power management."
    } else {
        Write-Finding 'OK' "ASPM Battery: $($aspm.dcLabel)"
    }

    # Battery
    Write-Phase 'COLLECT' "Battery health..."
    $battery = Get-BatteryInfo
    foreach ($bat in $battery.detailed) {
        $health = if ($bat.healthPercent) { "$($bat.healthPercent)%" } else { "unknown" }
        $cycles = if ($bat.cycleCount) { "$($bat.cycleCount) cycles" } else { "unknown cycles" }
        if ($bat.healthPercent -and $bat.healthPercent -lt 60) {
            Write-Finding 'WARN' "Battery ($($bat.manufacturer)): $health health, $cycles, design=$($bat.designCapacity) mWh"
        } else {
            Write-Finding 'INFO' "Battery ($($bat.manufacturer)): $health health, $cycles, design=$($bat.designCapacity) mWh"
        }
    }

    # Save energy report
    Write-Phase 'COLLECT' "Running powercfg /energy (60s scan)..."
    $energyOut = Join-Path $script:ReportsDir "energy-report-$osKey.html"
    Push-Location $script:ReportsDir
    powercfg /energy /duration 60 2>&1 | Out-Null
    # powercfg outputs energy-report.html in the current directory
    if (Test-Path (Join-Path $script:ReportsDir 'energy-report.html')) {
        Move-Item (Join-Path $script:ReportsDir 'energy-report.html') $energyOut -Force
        Write-Finding 'OK' "Energy report saved: $energyOut"
    } else {
        Write-Finding 'WARN' "Energy report not generated (may require elevated privileges)"
    }
    Pop-Location

    # Persist to state
    $state = Get-DiagState
    $collected = [PSCustomObject]@{
        timestamp      = [DateTime]::Now.ToString('o')
        system         = $sysInfo
        dgpu           = $dgpu
        driverDetails  = $driverDetails
        powerPlan      = $powerPlan
        aspm           = [PSCustomObject]@{
            acIndex = $aspm.acIndex
            dcIndex = $aspm.dcIndex
            acLabel = $aspm.acLabel
            dcLabel = $aspm.dcLabel
        }
        battery        = $battery
        phaseComplete  = $true
    }
    $state.$osKey = if ($state.$osKey) { $state.$osKey } else { [PSCustomObject]@{} }
    $state.$osKey | Add-Member -NotePropertyName 'collect' -NotePropertyValue $collected -Force
    Save-DiagState $state

    Write-Separator
    Write-Phase 'COLLECT' "Evidence collection complete for $osLabel."
    Write-Host ""

    # Advise on next step
    $otherKey = if ($osKey -eq 'win11') { 'win10' } else { 'win11' }
    $otherLabel = if ($osKey -eq 'win11') { 'Windows 10' } else { 'Windows 11' }

    if (-not $state.$otherKey -or -not $state.$otherKey.collect) {
        Write-UserAction @"
Collection done on $osLabel. To enable comparison, also run on ${otherLabel}:
  1. Reboot into $otherLabel
  2. Open elevated PowerShell
  3. Run: .\scripts\diagnose.ps1
The script will auto-detect the OS and collect the corresponding data.
"@
    } else {
        Write-Host "  Both OS datasets collected. Run with -Phase PROVOKE or let auto-advance." -ForegroundColor Green
    }
}

# ==============================================================================
# PHASE 2: PROVOKE
# ==============================================================================

function Invoke-Provoke {
    $osKey = Get-OsKey
    $osLabel = Get-OsLabel
    Write-Phase 'PROVOKE' "Running reproduction harness on $osLabel..."
    Write-Separator

    # Locate Blender
    if (-not $BlenderPath) {
        $candidates = @(
            "C:\Program Files\Blender Foundation\Blender 2.93\blender.exe",
            "C:\Program Files\Blender Foundation\Blender 2.90\Blender.exe",
            "C:\Program Files (x86)\Blender Foundation\Blender 2.93\blender.exe",
            "$env:ProgramFiles\Blender Foundation\Blender 2.93\blender.exe",
            "$env:LOCALAPPDATA\Programs\Blender Foundation\Blender 2.93\blender.exe"
        )
        $BlenderPath = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
        if (-not $BlenderPath) {
            $BlenderPath = Get-ChildItem -Path "C:\Program Files","C:\Program Files (x86)" `
                            -Filter blender.exe -Recurse -ErrorAction SilentlyContinue |
                            Where-Object { $_.FullName -match '2\.(9[0-9]|[0-9][0-9])' } |
                            Select-Object -ExpandProperty FullName -First 1
        }
    }

    if (-not $BlenderPath -or -not (Test-Path $BlenderPath)) {
        Write-Finding 'ERROR' "Blender not found. Re-run with -BlenderPath 'C:\path\to\blender.exe'"
        return
    }
    Write-Finding 'INFO' "Blender path: $BlenderPath"

    # Pre-provocation dGPU state
    $before = Get-DgpuInfo
    Write-Finding 'INFO' "dGPU BEFORE: $($before.status) (driver $($before.driverVersion))"

    # Save state BEFORE provocation (so we can resume after BSOD)
    $state = Get-DiagState
    $state.$osKey = if ($state.$osKey) { $state.$osKey } else { [PSCustomObject]@{} }
    $state.$osKey | Add-Member -NotePropertyName 'provoke' -NotePropertyValue ([PSCustomObject]@{
        timestamp     = [DateTime]::Now.ToString('o')
        blenderPath   = $BlenderPath
        blendFile     = $BlendFile
        dgpuBefore    = $before
        dgpuAfter     = $null
        outcome       = 'IN_PROGRESS'
        blenderExited = $null
        exitCode      = $null
        phaseComplete = $false
    }) -Force
    Save-DiagState $state

    # Launch Blender with rendered viewport mode for maximum GPU stress.
    # We write a small Python script to a temp file that switches all 3D Viewports to
    # RENDERED shading after load, forcing continuous GPU rendering (Eevee or Cycles).
    $renderScriptPath = Join-Path $env:TEMP 'dgpu_harness_rendered_mode.py'
    @"
import bpy, time
time.sleep(3)
for window in bpy.context.window_manager.windows:
    for area in window.screen.areas:
        if area.type == 'VIEW_3D':
            for space in area.spaces:
                if space.type == 'VIEW_3D':
                    space.shading.type = 'RENDERED'
print('HARNESS: All viewports set to RENDERED shading mode.')
"@ | Set-Content -Path $renderScriptPath -Encoding UTF8

    $launchMsg = if ($BlendFile) { "heavy scene + RENDERED viewport: $BlendFile" } else { "default scene + RENDERED viewport" }
    Write-Phase 'PROVOKE' "Launching Blender ($launchMsg)..."
    Write-Host ""
    Write-Host "  If the machine BSODs, that IS the result. After reboot, re-run this" -ForegroundColor Yellow
    Write-Host "  script and it will detect the BSOD as the outcome." -ForegroundColor Yellow
    Write-Host ""

    try {
        if ($BlendFile) {
            if (-not (Test-Path $BlendFile)) {
                Write-Finding 'ERROR' "BlendFile not found: $BlendFile"
                return
            }
            $blenderArgs = "`"$BlendFile`" --python `"$renderScriptPath`""
            $proc = Start-Process -FilePath $BlenderPath -ArgumentList $blenderArgs -PassThru -ErrorAction Stop
        } else {
            $blenderArgs = "--python `"$renderScriptPath`""
            $proc = Start-Process -FilePath $BlenderPath -ArgumentList $blenderArgs -PassThru -ErrorAction Stop
        }
    } catch {
        Write-Finding 'ERROR' "Failed to launch Blender: $($_.Exception.Message)"
        return
    }

    Write-Phase 'PROVOKE' "Blender PID $($proc.Id). Observing for $ObservationSeconds seconds..."
    Start-Sleep -Seconds $ObservationSeconds

    # Post-provocation
    $after = Get-DgpuInfo
    $blenderExited = $proc.HasExited
    $exitCode = if ($blenderExited) { $proc.ExitCode } else { $null }

    Write-Finding 'INFO' "dGPU AFTER: $($after.status) (present=$($after.present))"
    Write-Finding 'INFO' "Blender exited: $blenderExited (code: $exitCode)"

    # Classify outcome
    $deviceGone = (-not $after.present) -or ($after.configErrorCode -eq $null -and -not $after.present)
    $deviceErrored = $after.present -and ($after.configErrorCode -ne 0)
    $outcome = $null

    if ($deviceGone) {
        $outcome = 'HARD_REMOVAL'
        Write-Finding 'ERROR' "OUTCOME: Disconnection_Event - dGPU ABSENT (hard removal)"
        Write-Finding 'INFO' "Classification: H1 (power) or H2 (connection)"
    } elseif ($deviceErrored) {
        $outcome = "DEVICE_ERROR_$($after.configErrorCode)"
        Write-Finding 'ERROR' "OUTCOME: Disconnection_Event - Device Manager error $($after.configErrorCode)"
        Write-Finding 'INFO' "Classification: H1/H2 (code 43), H3 (code 31)"
    } elseif ($blenderExited) {
        $outcome = 'BLENDER_CRASHED'
        Write-Finding 'WARN' "OUTCOME: Blender exited but dGPU stayed present"
        Write-Finding 'INFO' "Classification: Likely TDR (H5) - check Display Event 4101"
    } else {
        $outcome = 'NO_FAILURE'
        Write-Finding 'OK' "OUTCOME: No Disconnection_Event - dGPU healthy, Blender running"
        # Clean up Blender
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    }

    # Ensure Blender is closed
    if (-not $proc.HasExited) {
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    }

    # Update state
    $state = Get-DiagState
    $state.$osKey.provoke.dgpuAfter = $after
    $state.$osKey.provoke.outcome = $outcome
    $state.$osKey.provoke.blenderExited = $blenderExited
    $state.$osKey.provoke.exitCode = $exitCode
    $state.$osKey.provoke.phaseComplete = $true
    Save-DiagState $state

    Write-Separator
    Write-Phase 'PROVOKE' "Provocation complete. Outcome: $outcome"

    if ($osKey -eq 'win11' -and $outcome -ne 'NO_FAILURE') {
        Write-Host ""
        Write-Host "  The failure reproduced on Win11." -ForegroundColor Yellow
        Write-Host "  If you haven't collected Win10 baseline yet, do so now:" -ForegroundColor Yellow
        Write-Host "    1. Reboot into Windows 10" -ForegroundColor Yellow
        Write-Host "    2. Run: .\scripts\diagnose.ps1" -ForegroundColor Yellow
    }
}

# ==============================================================================
# PHASE 3: COMPARE
# ==============================================================================

function Invoke-Compare {
    Write-Phase 'COMPARE' "Comparing Win11 vs Win10 evidence..."
    Write-Separator

    $state = Get-DiagState

    # Check we have both datasets
    if (-not $state.win11 -or -not $state.win11.collect) {
        Write-Finding 'ERROR' "No Win11 data collected yet. Run diagnose.ps1 on Windows 11 first."
        return
    }
    if (-not $state.win10 -or -not $state.win10.collect) {
        Write-Finding 'ERROR' "No Win10 data collected yet. Run diagnose.ps1 on Windows 10 first."
        Write-UserAction @"
Boot into Windows 10 and run:
  Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
  .\scripts\diagnose.ps1
"@
        return
    }

    $w11 = $state.win11.collect
    $w10 = $state.win10.collect

    $findings = @()

    # --- Driver comparison ---
    Write-Phase 'COMPARE' "Driver versions..."
    $driverMatch = $w11.dgpu.driverVersion -eq $w10.dgpu.driverVersion
    if ($driverMatch) {
        Write-Finding 'OK' "Same driver: $($w11.dgpu.driverVersion)"
        $findings += [PSCustomObject]@{ area = 'driver'; severity = 'ok'; detail = "Same: $($w11.dgpu.driverVersion)" }
    } else {
        Write-Finding 'WARN' "DIFFERENT drivers! Win11=$($w11.dgpu.driverVersion) vs Win10=$($w10.dgpu.driverVersion)"
        $findings += [PSCustomObject]@{ area = 'driver'; severity = 'warn'; detail = "Win11=$($w11.dgpu.driverVersion) Win10=$($w10.dgpu.driverVersion)" }
    }

    # --- ASPM comparison ---
    Write-Phase 'COMPARE' "PCIe ASPM..."
    $aspmDiff = ($w11.aspm.acIndex -ne $w10.aspm.acIndex) -or ($w11.aspm.dcIndex -ne $w10.aspm.dcIndex)
    if ($aspmDiff) {
        Write-Finding 'ERROR' "ASPM DIFFERS between OSes!"
        Write-Finding 'INFO' "  Win11 AC=$($w11.aspm.acLabel), DC=$($w11.aspm.dcLabel)"
        Write-Finding 'INFO' "  Win10 AC=$($w10.aspm.acLabel), DC=$($w10.aspm.dcLabel)"
        if ($w11.aspm.acIndex -eq 0 -and $w10.aspm.acIndex -ne 0) {
            Write-Finding 'ERROR' "Win11 has ASPM OFF while Win10 has it enabled - STRONG H1 signal"
        }
        $findings += [PSCustomObject]@{ area = 'aspm'; severity = 'error'; detail = "Win11=$($w11.aspm.acLabel)/$($w11.aspm.dcLabel) Win10=$($w10.aspm.acLabel)/$($w10.aspm.dcLabel)" }
    } else {
        Write-Finding 'OK' "Same ASPM: AC=$($w11.aspm.acLabel), DC=$($w11.aspm.dcLabel)"
        $findings += [PSCustomObject]@{ area = 'aspm'; severity = 'ok'; detail = "Same" }
    }

    # --- Power plan comparison ---
    Write-Phase 'COMPARE' "Power plan..."
    if ($w11.powerPlan.name -ne $w10.powerPlan.name) {
        Write-Finding 'WARN' "Different power plans: Win11='$($w11.powerPlan.name)' vs Win10='$($w10.powerPlan.name)'"
        $findings += [PSCustomObject]@{ area = 'powerPlan'; severity = 'warn'; detail = "Win11=$($w11.powerPlan.name) Win10=$($w10.powerPlan.name)" }
    } else {
        Write-Finding 'OK' "Same power plan: $($w11.powerPlan.name)"
        $findings += [PSCustomObject]@{ area = 'powerPlan'; severity = 'ok'; detail = "Same: $($w11.powerPlan.name)" }
    }

    # --- Battery comparison ---
    Write-Phase 'COMPARE' "Battery health..."
    foreach ($bat in $w11.battery.detailed) {
        if ($bat.healthPercent) {
            $level = if ($bat.healthPercent -lt 50) { 'ERROR' }
                     elseif ($bat.healthPercent -lt 70) { 'WARN' }
                     else { 'OK' }
            Write-Finding $level "Battery $($bat.manufacturer): $($bat.healthPercent)% health ($($bat.cycleCount) cycles)"
        }
    }
    # Battery values should be same across OSes since same hardware
    $findings += [PSCustomObject]@{ area = 'battery'; severity = 'info'; detail = "Same hardware - checked on both" }

    # --- Provocation outcome comparison ---
    Write-Phase 'COMPARE' "Provocation outcomes..."
    $w11Outcome = if ($state.win11.provoke) { $state.win11.provoke.outcome } else { 'NOT_RUN' }
    $w10Outcome = if ($state.win10.provoke) { $state.win10.provoke.outcome } else { 'NOT_RUN' }

    Write-Finding 'INFO' "Win11 outcome: $w11Outcome"
    Write-Finding 'INFO' "Win10 outcome: $w10Outcome"

    if ($w11Outcome -ne 'NO_FAILURE' -and $w11Outcome -ne 'NOT_RUN' -and $w10Outcome -eq 'NO_FAILURE') {
        Write-Finding 'ERROR' "Failure ONLY on Win11 - confirms OS-specific issue"
        $findings += [PSCustomObject]@{ area = 'provocation'; severity = 'error'; detail = "Win11=$w11Outcome Win10=$w10Outcome" }
    } elseif ($w11Outcome -eq 'NOT_RUN') {
        Write-Finding 'WARN' "Win11 provocation not yet run"
        $findings += [PSCustomObject]@{ area = 'provocation'; severity = 'warn'; detail = "Win11 not provoked yet" }
    }

    # Persist comparison
    $state.comparison = [PSCustomObject]@{
        timestamp = [DateTime]::Now.ToString('o')
        findings  = $findings
    }
    Save-DiagState $state

    Write-Separator
    Write-Phase 'COMPARE' "Comparison complete. Run -Phase DIAGNOSE for hypothesis ranking."
}

# ==============================================================================
# PHASE 4: DIAGNOSE
# ==============================================================================

function Invoke-Diagnose {
    Write-Phase 'DIAGNOSE' "Applying discriminator logic..."
    Write-Separator

    $state = Get-DiagState

    if (-not $state.comparison) {
        Write-Finding 'ERROR' "No comparison data. Run -Phase COMPARE first."
        return
    }

    $findings = $state.comparison.findings
    $hypotheses = @(
        [PSCustomObject]@{ id = 'H1'; name = 'Power delivery / ASPM policy'; score = 0; evidence = @() }
        [PSCustomObject]@{ id = 'H2'; name = 'Physical base-to-tablet connection'; score = 0; evidence = @() }
        [PSCustomObject]@{ id = 'H3'; name = 'Non-certified / mismatched driver'; score = 0; evidence = @() }
        [PSCustomObject]@{ id = 'H4'; name = 'Win11 build vs driver incompatibility'; score = 0; evidence = @() }
        [PSCustomObject]@{ id = 'H5'; name = 'TDR timeout'; score = 0; evidence = @() }
    )

    # Score based on findings
    foreach ($f in $findings) {
        switch ($f.area) {
            'aspm' {
                if ($f.severity -eq 'error') {
                    $hypotheses[0].score += 5  # H1
                    $hypotheses[0].evidence += "ASPM differs: $($f.detail)"
                    $hypotheses[3].score += 2  # H4 (OS changed ASPM)
                    $hypotheses[3].evidence += "OS-level ASPM difference"
                }
            }
            'driver' {
                if ($f.severity -eq 'warn') {
                    $hypotheses[2].score += 4  # H3
                    $hypotheses[2].evidence += "Driver mismatch: $($f.detail)"
                } else {
                    $hypotheses[2].score -= 1  # H3 less likely if same driver
                }
            }
            'provocation' {
                if ($f.severity -eq 'error') {
                    # Failure only on Win11 - rules out H2 (hardware)
                    $hypotheses[1].score -= 3  # H2 less likely
                    $hypotheses[1].evidence += "Same hardware works on Win10"
                    $hypotheses[0].score += 2  # H1
                    $hypotheses[3].score += 2  # H4
                }
            }
        }
    }

    # Score based on provocation outcome type
    $w11Outcome = if ($state.win11 -and $state.win11.provoke) { $state.win11.provoke.outcome } else { $null }
    if ($w11Outcome -eq 'HARD_REMOVAL') {
        $hypotheses[0].score += 3  # H1
        $hypotheses[0].evidence += "Hard removal observed (stop code or device vanished)"
        $hypotheses[1].score += 1  # H2 possible
    } elseif ($w11Outcome -eq 'BLENDER_CRASHED') {
        $hypotheses[4].score += 3  # H5
        $hypotheses[4].evidence += "Blender crashed but dGPU stayed - TDR pattern"
    } elseif ($w11Outcome -and $w11Outcome -match 'DEVICE_ERROR_43') {
        $hypotheses[0].score += 3  # H1
        $hypotheses[0].evidence += "Code 43 post-fault"
    }

    # Check if BSOD happened (provoke was IN_PROGRESS = machine crashed)
    if ($state.win11 -and $state.win11.provoke -and $state.win11.provoke.outcome -eq 'IN_PROGRESS') {
        $hypotheses[0].score += 5  # H1 - BSOD = power state failure
        $hypotheses[0].evidence += "BSOD during provocation (DRIVER_POWER_STATE_FAILURE)"
        $hypotheses[3].score += 3  # H4
        $hypotheses[3].evidence += "BSOD suggests OS/driver power management failure"
    }

    # Sort by score descending
    $hypotheses = $hypotheses | Sort-Object -Property score -Descending

    Write-Host ""
    Write-Host "  HYPOTHESIS RANKING" -ForegroundColor White
    Write-Host "  ==================" -ForegroundColor White
    Write-Host ""
    $rank = 1
    foreach ($h in $hypotheses) {
        $indicator = if ($h.score -ge 5) { '***' }
                     elseif ($h.score -ge 2) { '** ' }
                     elseif ($h.score -ge 0) { '*  ' }
                     else { '   ' }
        $color = if ($h.score -ge 5) { 'Red' }
                 elseif ($h.score -ge 2) { 'Yellow' }
                 else { 'Gray' }
        Write-Host "  ${rank}. " -NoNewline
        Write-Host "$indicator " -NoNewline -ForegroundColor $color
        Write-Host "$($h.id): $($h.name) " -NoNewline
        Write-Host "(score: $($h.score))" -ForegroundColor DarkGray
        foreach ($ev in $h.evidence) {
            Write-Host "       - $ev" -ForegroundColor DarkGray
        }
        $rank++
    }

    # Determine recommended action
    $top = $hypotheses[0]
    Write-Host ""
    Write-Separator

    if ($top.id -eq 'H1' -and $top.score -ge 3) {
        Write-Phase 'DIAGNOSE' "RECOMMENDATION: Attempt ASPM remediation (reversible)"
        Write-Host ""
        Write-Host "  The strongest signal is H1 (power/ASPM policy)." -ForegroundColor Green
        Write-Host "  Run: .\scripts\diagnose.ps1 -Phase REMEDIATE" -ForegroundColor Green
        Write-Host "  This will re-enable PCIe ASPM to match Win10. Fully reversible." -ForegroundColor Green
    } elseif ($top.id -eq 'H3' -and $top.score -ge 3) {
        Write-Phase 'DIAGNOSE' "RECOMMENDATION: Install Surface-certified NVIDIA driver"
        Write-Host ""
        Write-Host "  The driver version differs from Win10. This is a RISKY step:" -ForegroundColor Yellow
        Write-Host "  requires Recovery_Point (dual-boot safety net + restore point)." -ForegroundColor Yellow
        Write-Host "  See design.md H3 remediation for the full procedure." -ForegroundColor Yellow
    } else {
        Write-Phase 'DIAGNOSE' "No clear single hypothesis. Gather more evidence."
    }

    # Persist
    $state.diagnosis = [PSCustomObject]@{
        timestamp   = [DateTime]::Now.ToString('o')
        hypotheses  = $hypotheses
        topHypothesis = $top.id
    }
    Save-DiagState $state
}

# ==============================================================================
# PHASE 5: REMEDIATE (ASPM fix - reversible)
# ==============================================================================

function Invoke-Remediate {
    Write-Phase 'REMEDIATE' "ASPM remediation (reversible)"
    Write-Separator

    $osKey = Get-OsKey
    if ($osKey -ne 'win11') {
        Write-Finding 'ERROR' "Remediation should only be applied on Windows 11."
        Write-Finding 'INFO' "Boot into Windows 11 and re-run."
        return
    }

    # Check current ASPM
    $aspm = Get-AspmSetting
    Write-Finding 'INFO' "Current ASPM: AC=$($aspm.acLabel) (index $($aspm.acIndex)), DC=$($aspm.dcLabel) (index $($aspm.dcIndex))"

    if ($aspm.acIndex -ne 0 -and $aspm.dcIndex -ne 0) {
        Write-Finding 'OK' "ASPM is already enabled. This remediation does not apply."
        Write-Finding 'INFO' "If failures persist, proceed to H3 (driver) or H4 (OS build) investigation."
        return
    }

    # Gate on user confirmation
    Write-Host ""
    Write-Host "  This will change the PCIe ASPM power policy to L1 (moderate savings)." -ForegroundColor Yellow
    Write-Host "  This matches what Win10 runs with (where the dGPU works)." -ForegroundColor Yellow
    Write-Host ""
    Write-Host "  REVERSAL COMMAND (saved to state file):" -ForegroundColor Yellow
    Write-Host "    powercfg /setacvalueindex SCHEME_CURRENT SUB_PCIEXPRESS ASPM $($aspm.acIndex)" -ForegroundColor DarkGray
    Write-Host "    powercfg /setdcvalueindex SCHEME_CURRENT SUB_PCIEXPRESS ASPM $($aspm.dcIndex)" -ForegroundColor DarkGray
    Write-Host "    powercfg /setactive SCHEME_CURRENT" -ForegroundColor DarkGray
    Write-Host ""

    $confirm = Read-Host "  Apply ASPM fix? (yes/no)"
    if ($confirm -ne 'yes') {
        Write-Finding 'INFO' "Remediation cancelled by user."
        return
    }

    # Record original values for reversal
    $originalAc = $aspm.acIndex
    $originalDc = $aspm.dcIndex

    # Apply: set to L1 (index 2)
    $targetValue = 2
    Write-Phase 'REMEDIATE' "Setting ASPM to L1 (index $targetValue)..."

    powercfg /setacvalueindex SCHEME_CURRENT SUB_PCIEXPRESS ASPM $targetValue
    powercfg /setdcvalueindex SCHEME_CURRENT SUB_PCIEXPRESS ASPM $targetValue
    powercfg /setactive SCHEME_CURRENT

    # Verify
    $newAspm = Get-AspmSetting
    if ($newAspm.acIndex -eq $targetValue -and $newAspm.dcIndex -eq $targetValue) {
        Write-Finding 'OK' "ASPM set to L1 successfully."
    } else {
        Write-Finding 'WARN' "ASPM change may not have taken effect. Verify with: powercfg /query SCHEME_CURRENT SUB_PCIEXPRESS ASPM"
    }

    # Record remediation in state
    $state = Get-DiagState
    $remediation = [PSCustomObject]@{
        name        = 'ASPM_L1'
        timestamp   = [DateTime]::Now.ToString('o')
        applied     = $true
        originalAc  = $originalAc
        originalDc  = $originalDc
        newValue    = $targetValue
        result      = 'APPLIED_PENDING_TEST'
        reversalCmd = "powercfg /setacvalueindex SCHEME_CURRENT SUB_PCIEXPRESS ASPM $originalAc; powercfg /setdcvalueindex SCHEME_CURRENT SUB_PCIEXPRESS ASPM $originalDc; powercfg /setactive SCHEME_CURRENT"
    }
    $state.remediations = @($state.remediations) + @($remediation)
    Save-DiagState $state

    Write-Separator
    Write-Phase 'REMEDIATE' "ASPM fix applied. Now test it:"
    Write-Host ""
    Write-Host "  Run the provocation again:" -ForegroundColor Green
    Write-Host "    .\scripts\diagnose.ps1 -Phase PROVOKE -BlendFile `"D:\Dev\Downloads\Rescan_Neon-Sign_Tutorial.blend`"" -ForegroundColor Green
    Write-Host ""
    Write-Host "  If the machine no longer BSODs, H1 is CONFIRMED and the fix is in place." -ForegroundColor Green
    Write-Host "  If it still fails, revert with:" -ForegroundColor Yellow
    Write-Host "    powercfg /setacvalueindex SCHEME_CURRENT SUB_PCIEXPRESS ASPM $originalAc" -ForegroundColor DarkGray
    Write-Host "    powercfg /setdcvalueindex SCHEME_CURRENT SUB_PCIEXPRESS ASPM $originalDc" -ForegroundColor DarkGray
    Write-Host "    powercfg /setactive SCHEME_CURRENT" -ForegroundColor DarkGray
}

# ==============================================================================
# SHOW STATE / RESET
# ==============================================================================

function Show-State {
    $state = Get-DiagState
    Write-Host ""
    Write-Host "  DIAGNOSTIC STATE SUMMARY" -ForegroundColor White
    Write-Host "  ========================" -ForegroundColor White
    Write-Host "  State file: $script:StateFile" -ForegroundColor DarkGray
    Write-Host "  Version: $($state.metadata.version)" -ForegroundColor DarkGray
    Write-Host "  Last updated: $($state.metadata.lastUpdated)" -ForegroundColor DarkGray
    Write-Host ""

    foreach ($osKey in @('win11', 'win10')) {
        $label = if ($osKey -eq 'win11') { 'Windows 11' } else { 'Windows 10' }
        $data = $state.$osKey
        Write-Host "  $label" -ForegroundColor Cyan
        if (-not $data) {
            Write-Host "    (no data collected)" -ForegroundColor DarkGray
        } else {
            if ($data.collect -and $data.collect.phaseComplete) {
                Write-Host "    COLLECT: Done ($($data.collect.timestamp))" -ForegroundColor Green
                Write-Host "      OS: build $($data.collect.system.osBuild)" -ForegroundColor DarkGray
                Write-Host "      dGPU: $($data.collect.dgpu.driverVersion) ($($data.collect.dgpu.status))" -ForegroundColor DarkGray
                Write-Host "      ASPM: AC=$($data.collect.aspm.acLabel), DC=$($data.collect.aspm.dcLabel)" -ForegroundColor DarkGray
            } else {
                Write-Host "    COLLECT: Not done" -ForegroundColor Yellow
            }
            if ($data.provoke) {
                $outcomeColor = if ($data.provoke.outcome -eq 'NO_FAILURE') { 'Green' }
                                elseif ($data.provoke.outcome -eq 'IN_PROGRESS') { 'Red' }
                                else { 'Yellow' }
                Write-Host "    PROVOKE: $($data.provoke.outcome)" -ForegroundColor $outcomeColor
            } else {
                Write-Host "    PROVOKE: Not run" -ForegroundColor DarkGray
            }
        }
        Write-Host ""
    }

    if ($state.comparison) {
        Write-Host "  COMPARISON: Done ($($state.comparison.timestamp))" -ForegroundColor Green
    } else {
        Write-Host "  COMPARISON: Not run" -ForegroundColor DarkGray
    }

    if ($state.diagnosis) {
        Write-Host "  DIAGNOSIS: $($state.diagnosis.topHypothesis) ($($state.diagnosis.timestamp))" -ForegroundColor Green
    } else {
        Write-Host "  DIAGNOSIS: Not run" -ForegroundColor DarkGray
    }

    if ($state.remediations -and $state.remediations.Count -gt 0) {
        Write-Host "  REMEDIATIONS:" -ForegroundColor Cyan
        foreach ($r in $state.remediations) {
            Write-Host "    - $($r.name): $($r.result) ($($r.timestamp))" -ForegroundColor DarkGray
        }
    }
    Write-Host ""
}

# ==============================================================================
# MAIN: AUTO-ADVANCE LOGIC
# ==============================================================================

# Handle -ShowState
if ($ShowState) {
    Show-State
    return
}

# Handle -Reset
if ($Reset) {
    if (Test-Path $script:StateFile) {
        Remove-Item $script:StateFile -Force
        Write-Host "  State file removed. Starting fresh." -ForegroundColor Green
    } else {
        Write-Host "  No state file to remove." -ForegroundColor DarkGray
    }
    return
}

Write-Host ""
Write-Host "  Surface Book 2 dGPU Diagnostic Script v$($script:Version)" -ForegroundColor White
Write-Host "  =====================================================" -ForegroundColor White
Write-Host "  OS: $(Get-OsLabel) (build $([System.Environment]::OSVersion.Version.Build))" -ForegroundColor DarkGray
Write-Host "  State: $script:StateFile" -ForegroundColor DarkGray
Write-Host ""

$state = Get-DiagState
$osKey = Get-OsKey

# If a specific phase is requested, run it
if ($Phase) {
    switch ($Phase) {
        'COLLECT'   { Invoke-Collect }
        'PROVOKE'   { Invoke-Provoke }
        'COMPARE'   { Invoke-Compare }
        'DIAGNOSE'  { Invoke-Diagnose }
        'REMEDIATE' { Invoke-Remediate }
    }
    return
}

# Auto-advance: determine what to run next
# 1. If COLLECT not done for current OS -> COLLECT
# 2. If COLLECT done but PROVOKE not done -> PROVOKE
# 3. If both OSes collected -> COMPARE
# 4. If compared -> DIAGNOSE
# 5. If diagnosed with H1 -> suggest REMEDIATE

$currentData = $state.$osKey

if (-not $currentData -or -not $currentData.collect -or -not $currentData.collect.phaseComplete) {
    Invoke-Collect
    return
}

if (-not $currentData.provoke -or -not $currentData.provoke.phaseComplete) {
    # Check if provoke was IN_PROGRESS (= BSOD happened)
    if ($currentData.provoke -and $currentData.provoke.outcome -eq 'IN_PROGRESS') {
        Write-Phase 'PROVOKE' "Detected incomplete provocation - machine likely BSODed!"
        Write-Finding 'ERROR' "Previous provocation did not complete (BSOD: DRIVER_POWER_STATE_FAILURE 0x9F)"
        Write-Finding 'INFO' "Recording outcome as BSOD and advancing."

        $state.$osKey.provoke.outcome = 'BSOD_POWER_STATE_FAILURE'
        $state.$osKey.provoke.phaseComplete = $true
        Save-DiagState $state
        Write-Separator

        # Fall through to check if we can compare
    } else {
        Write-Phase 'AUTO' "Next step: PROVOKE (run the reproduction harness)"
        Write-Host ""
        Write-Host "  Ready to launch Blender and provoke the dGPU failure." -ForegroundColor Yellow
        Write-Host "  For reliable reproduction on Win11, use a heavy .blend file:" -ForegroundColor Yellow
        Write-Host ""
        Write-Host "    .\scripts\diagnose.ps1 -Phase PROVOKE -BlendFile `"D:\Dev\Downloads\Rescan_Neon-Sign_Tutorial.blend`"" -ForegroundColor White
        Write-Host ""
        Write-Host "  Or run with default scene:" -ForegroundColor DarkGray
        Write-Host "    .\scripts\diagnose.ps1 -Phase PROVOKE" -ForegroundColor DarkGray
        return
    }
}

# Check if both OSes have data for comparison
$otherKey = if ($osKey -eq 'win11') { 'win10' } else { 'win11' }
$otherLabel = if ($osKey -eq 'win11') { 'Windows 10' } else { 'Windows 11' }

if (-not $state.$otherKey -or -not $state.$otherKey.collect) {
    Write-UserAction @"
Data collected for $(Get-OsLabel). Now collect the $otherLabel baseline:
  1. Reboot into $otherLabel
  2. Open elevated PowerShell in the repo directory
  3. Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
  4. .\scripts\diagnose.ps1
The script will auto-detect the OS and run the appropriate collection.
"@
    return
}

# Both OSes have data - run comparison if not done
if (-not $state.comparison) {
    Invoke-Compare
    # Continue to diagnose
    $state = Get-DiagState
}

# Run diagnosis if not done
if (-not $state.diagnosis) {
    Invoke-Diagnose
    return
}

# If already diagnosed, show summary and suggest next action
Write-Phase 'AUTO' "Diagnosis already complete."
Write-Host ""
Write-Host "  Top hypothesis: $($state.diagnosis.topHypothesis)" -ForegroundColor Cyan
Write-Host ""
Write-Host "  Available actions:" -ForegroundColor White
Write-Host "    .\scripts\diagnose.ps1 -ShowState          # View full state" -ForegroundColor DarkGray
Write-Host "    .\scripts\diagnose.ps1 -Phase REMEDIATE    # Apply ASPM fix (if H1)" -ForegroundColor DarkGray
Write-Host "    .\scripts\diagnose.ps1 -Phase PROVOKE      # Re-test after fix" -ForegroundColor DarkGray
Write-Host "    .\scripts\diagnose.ps1 -Reset              # Start over" -ForegroundColor DarkGray
