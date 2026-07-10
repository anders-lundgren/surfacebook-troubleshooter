#Requires -Version 5.1
<#
    extract-events.ps1 -- Event log extractor for the dGPU reproduction harness
    ---------------------------------------------------------------------------
    PURPOSE : Parse dgpu-repro-log.txt, extract the time window of each run, then
              query the Windows Event Log for dGPU-relevant events within those windows.
    SAFETY  : Read-only. Changes nothing. Installs nothing.
    RUN AS  : Elevated PowerShell (Run as administrator) -- required for some event logs.
    OUTPUT  : Console + optional file (see -OutPath).

    Extracts events from the following sources/IDs (per design.md Component 2/3):
      - Display            4101        TDR recovery
      - Display            141         Hardware error (LiveKernelEvent)
      - nvlddmkm           0,13,14    NVIDIA kernel-mode driver faults
      - Kernel-PnP          219        Driver load failure / surprise removal
      - Kernel-PnP          411,441    Device config / removal problems
      - WHEA-Logger         17,18      PCIe bus errors (corrected/uncorrected)
      - Kernel-Power        41         Power loss / unexpected shutdown
      - Application         1000,1001  Application crash (Blender / display driver)

    Usage:
      .\extract-events.ps1                           # auto-detects log on Desktop
      .\extract-events.ps1 -LogPath "C:\path\to\dgpu-repro-log.txt"
      .\extract-events.ps1 -RunIndex 2              # only extract for run #2
      .\extract-events.ps1 -OutPath "$env:USERPROFILE\Desktop\events-extracted.txt"
      .\extract-events.ps1 -MarginSeconds 10        # widen the window by 10s each side
#>

[CmdletBinding()]
param(
    # Path to the reproduction harness log file.
    [string] $LogPath = "$env:USERPROFILE\Desktop\dgpu-repro-log.txt",

    # Extract events only for this run number (1-based). 0 = all runs.
    [int] $RunIndex = 0,

    # Seconds to extend the time window before/after the run (catches delayed logging).
    [int] $MarginSeconds = 5,

    # Optional output file path. If omitted, output goes to console only.
    [string] $OutPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

# --- Helpers -----------------------------------------------------------------

function Write-Out {
    param([string] $Text)
    if ($script:OutPath) {
        $Text | Out-File -FilePath $script:OutPath -Append -Encoding utf8
    }
    Write-Host $Text
}

function Parse-Timestamp {
    param([string] $Line)
    # Harness timestamps are ISO-8601 at the start of each line, e.g.:
    # 2026-07-10T06:56:01.6342814+02:00  === RUN START ===
    if ($Line -match '^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d+[+\-]\d{2}:\d{2})') {
        return [DateTimeOffset]::Parse($Matches[1])
    }
    return $null
}

# --- Parse the harness log into run windows ----------------------------------

if (-not (Test-Path $LogPath)) {
    Write-Host "ERROR: Harness log not found at '$LogPath'. Specify -LogPath or run the harness first." -ForegroundColor Red
    exit 1
}

$logLines = Get-Content -Path $LogPath
$runs = @()
$currentRun = $null

foreach ($line in $logLines) {
    if ($line -match '=== RUN START ===') {
        $ts = Parse-Timestamp $line
        $currentRun = [pscustomobject]@{
            Start   = $ts
            End     = $null
            Lines   = [System.Collections.Generic.List[string]]::new()
            Outcome = ''
        }
        $currentRun.Lines.Add($line)
    }
    elseif ($line -match '=== RUN END ===' -and $null -ne $currentRun) {
        $ts = Parse-Timestamp $line
        $currentRun.End = $ts
        $currentRun.Lines.Add($line)
        $runs += $currentRun
        $currentRun = $null
    }
    elseif ($null -ne $currentRun) {
        $currentRun.Lines.Add($line)
        if ($line -match 'OUTCOME:') {
            $currentRun.Outcome = ($line -replace '^.*OUTCOME:\s*', '').Trim()
        }
    }
}

if ($runs.Count -eq 0) {
    Write-Host "ERROR: No complete runs found in '$LogPath'. Ensure the log has matching RUN START/END blocks." -ForegroundColor Red
    exit 1
}

Write-Out "==============================================================================="
Write-Out " dGPU Event Log Extractor -- $(Get-Date -Format 'o')"
Write-Out " Log file: $LogPath"
Write-Out " Runs found: $($runs.Count)"
Write-Out " Margin: +/-${MarginSeconds}s around each run window"
Write-Out "==============================================================================="
Write-Out ""

# --- Define the event queries ------------------------------------------------

# Each entry: LogName, ProviderName (or $null for any), list of Event IDs, label
$eventQueries = @(
    @{ Log = 'System'; Provider = 'Display';                             IDs = @(4101);        Label = 'TDR Recovery (Display 4101)' }
    @{ Log = 'System'; Provider = 'Display';                             IDs = @(141);         Label = 'Hardware Error (Display 141)' }
    @{ Log = 'System'; Provider = 'nvlddmkm';                           IDs = @(0,13,14);     Label = 'NVIDIA Driver Fault (nvlddmkm)' }
    @{ Log = 'System'; Provider = 'Microsoft-Windows-Kernel-PnP';        IDs = @(219,411,441); Label = 'Kernel-PnP (removal/config)' }
    @{ Log = 'System'; Provider = 'Microsoft-Windows-WHEA-Logger';       IDs = @(17,18);       Label = 'WHEA PCIe Bus Error' }
    @{ Log = 'System'; Provider = 'Microsoft-Windows-Kernel-Power';      IDs = @(41);          Label = 'Kernel-Power 41 (power loss)' }
    @{ Log = 'Application'; Provider = $null;                            IDs = @(1000,1001);   Label = 'Application Crash (1000/1001)' }
)

# --- Extract events for each run ---------------------------------------------

$selectedRuns = if ($RunIndex -gt 0 -and $RunIndex -le $runs.Count) {
    @($runs[$RunIndex - 1])
}
elseif ($RunIndex -gt $runs.Count) {
    Write-Host "ERROR: RunIndex $RunIndex exceeds available runs ($($runs.Count))." -ForegroundColor Red
    exit 1
}
else {
    $runs
}

$runNumber = if ($RunIndex -gt 0) { $RunIndex - 1 } else { 0 }

foreach ($run in $selectedRuns) {
    $runNumber++
    $windowStart = $run.Start.DateTime.AddSeconds(-$MarginSeconds)
    $windowEnd   = $run.End.DateTime.AddSeconds($MarginSeconds)

    Write-Out "-------------------------------------------------------------------------------"
    Write-Out " Run #$runNumber"
    Write-Out "   Window: $($windowStart.ToString('o'))  ->  $($windowEnd.ToString('o'))"
    Write-Out "   Outcome: $($run.Outcome)"
    Write-Out "-------------------------------------------------------------------------------"

    # Print the harness log summary for this run
    Write-Out ""
    Write-Out "  [Harness Log]"
    foreach ($rl in $run.Lines) {
        Write-Out "    $rl"
    }
    Write-Out ""

    # Query each event source
    $totalEvents = 0

    foreach ($q in $eventQueries) {
        $filterHash = @{
            LogName   = $q.Log
            StartTime = $windowStart
            EndTime   = $windowEnd
            ID        = $q.IDs
        }
        if ($q.Provider) {
            $filterHash['ProviderName'] = $q.Provider
        }

        $events = $null
        try {
            $events = @(Get-WinEvent -FilterHashtable $filterHash -ErrorAction SilentlyContinue 2>$null)
        }
        catch {
            $events = @()
        }
        if (-not $events) { $events = @() }

        if ($events.Count -gt 0) {
            Write-Out "  [$($q.Label)] -- $($events.Count) event(s) found"
            foreach ($evt in ($events | Sort-Object TimeCreated)) {
                $totalEvents++
                $msgLines = $evt.Message -split [Environment]::NewLine
                $msg = if ($msgLines.Count -gt 0) { $msgLines[0].Trim() } else { '(no message)' }
                if ($msg.Length -gt 120) { $msg = $msg.Substring(0, 117) + '...' }
                Write-Out ("    {0}  ID={1,-5} Source={2}" -f $evt.TimeCreated.ToString('HH:mm:ss.fff'), $evt.Id, $evt.ProviderName)
                Write-Out ("      {0}" -f $msg)
            }
        }
        else {
            Write-Out "  [$($q.Label)] -- (none)"
        }
    }

    Write-Out ""
    Write-Out "  Total relevant events in window: $totalEvents"

    # --- Classification summary (mirrors discriminator logic) --------------------
    Write-Out ""
    Write-Out "  [Discriminator Input]"

    # Re-query for specific classification signals
    $has4101 = $false
    $hasPnpRemoval = $false
    $hasWhea = $false
    $hasKernelPower41 = $false
    $has141 = $false
    $hasNvlddmkm = $false

    try {
        $e = @(Get-WinEvent -FilterHashtable @{ LogName='System'; ProviderName='Display'; ID=4101; StartTime=$windowStart; EndTime=$windowEnd } -ErrorAction SilentlyContinue 2>$null)
        if ($e.Count -gt 0) { $has4101 = $true }
    } catch { }

    try {
        $e = @(Get-WinEvent -FilterHashtable @{ LogName='System'; ProviderName='Microsoft-Windows-Kernel-PnP'; ID=@(219,411,441); StartTime=$windowStart; EndTime=$windowEnd } -ErrorAction SilentlyContinue 2>$null)
        if ($e.Count -gt 0) { $hasPnpRemoval = $true }
    } catch { }

    try {
        $e = @(Get-WinEvent -FilterHashtable @{ LogName='System'; ProviderName='Microsoft-Windows-WHEA-Logger'; ID=@(17,18); StartTime=$windowStart; EndTime=$windowEnd } -ErrorAction SilentlyContinue 2>$null)
        if ($e.Count -gt 0) { $hasWhea = $true }
    } catch { }

    try {
        $e = @(Get-WinEvent -FilterHashtable @{ LogName='System'; ProviderName='Microsoft-Windows-Kernel-Power'; ID=41; StartTime=$windowStart; EndTime=$windowEnd } -ErrorAction SilentlyContinue 2>$null)
        if ($e.Count -gt 0) { $hasKernelPower41 = $true }
    } catch { }

    try {
        $e = @(Get-WinEvent -FilterHashtable @{ LogName='System'; ProviderName='Display'; ID=141; StartTime=$windowStart; EndTime=$windowEnd } -ErrorAction SilentlyContinue 2>$null)
        if ($e.Count -gt 0) { $has141 = $true }
    } catch { }

    try {
        $e = @(Get-WinEvent -FilterHashtable @{ LogName='System'; ProviderName='nvlddmkm'; ID=@(0,13,14); StartTime=$windowStart; EndTime=$windowEnd } -ErrorAction SilentlyContinue 2>$null)
        if ($e.Count -gt 0) { $hasNvlddmkm = $true }
    } catch { }

    # Extract Device Manager error code from the harness log
    $devMgrCode = 'unknown'
    foreach ($rl in $run.Lines) {
        if ($rl -match 'dGPU AFTER:.*errorCode=(\S+)') {
            $devMgrCode = $Matches[1]
            break
        }
    }

    Write-Out "    Display 4101 (TDR):          $(if ($has4101) { 'YES' } else { 'no' })"
    Write-Out "    Display 141 (HW error):      $(if ($has141) { 'YES' } else { 'no' })"
    Write-Out "    nvlddmkm fault:              $(if ($hasNvlddmkm) { 'YES' } else { 'no' })"
    Write-Out "    Kernel-PnP removal/219:      $(if ($hasPnpRemoval) { 'YES' } else { 'no' })"
    Write-Out "    WHEA-Logger 17/18:           $(if ($hasWhea) { 'YES' } else { 'no' })"
    Write-Out "    Kernel-Power 41:             $(if ($hasKernelPower41) { 'YES' } else { 'no' })"
    Write-Out "    Device Manager code (after): $devMgrCode"

    # --- Classify ----------------------------------------------------------------
    $classification = 'AMBIGUOUS'
    $primaryHypothesis = '(none)'
    $followups = @()

    $deviceGone = $devMgrCode -in @('ABSENT', '43', '10', '47')
    $isTDR = $has4101 -and (-not $deviceGone)

    if ($isTDR) {
        $classification = 'TDR_CLASS'
        $primaryHypothesis = 'H5 (TDR timeout/recover)'
        $followups = @('H3', 'H4')
    }
    elseif ($deviceGone -and ($hasPnpRemoval -or $hasWhea -or $hasKernelPower41)) {
        if ($hasKernelPower41) {
            $classification = 'HARD_REMOVAL'
            $primaryHypothesis = 'H1 (power delivery)'
            $followups = @('H2')
        }
        elseif ($hasWhea) {
            $classification = 'HARD_REMOVAL'
            $primaryHypothesis = 'H2 (PCIe bus / connection)'
            $followups = @('H1')
        }
        else {
            $classification = 'HARD_REMOVAL'
            $primaryHypothesis = 'H2 (connection / surprise removal)'
            $followups = @('H1')
        }
    }
    elseif ($deviceGone) {
        # Device faulted but no corroborating system events
        $classification = 'HARD_REMOVAL (no corroborating system events)'
        $primaryHypothesis = 'H1 or H2 (power or connection)'
        $followups = @('H1', 'H2')
    }
    elseif ($devMgrCode -eq '31') {
        $classification = 'DRIVER_FAULT'
        $primaryHypothesis = 'H3 (non-certified driver)'
        $followups = @('H4')
    }
    elseif ($devMgrCode -eq '0' -and $run.Outcome -match 'No Disconnection') {
        $classification = 'NO_FAILURE'
        $primaryHypothesis = '(none -- no disconnection this run)'
        $followups = @()
    }

    Write-Out ""
    Write-Out "  [Classification]"
    Write-Out "    Class:              $classification"
    Write-Out "    Primary hypothesis: $primaryHypothesis"
    if ($followups.Count -gt 0) {
        Write-Out "    Follow-ups:         $($followups -join ', ')"
    }

    # Suggested next action
    Write-Out ""
    Write-Out "  [Suggested Next Steps]"
    switch -Wildcard ($classification) {
        'TDR_CLASS' {
            Write-Out "    - Confirm dGPU is still healthy in devmgmt.msc (no yellow triangle)."
            Write-Out "    - Compare driver version against Win10 baseline (H3 test)."
            Write-Out "    - If driver matches baseline, suspect H4 (Win11 build incompatibility)."
            Write-Out "    - Do NOT re-apply TdrDelay change without the conclusive measurement protocol."
        }
        'HARD_REMOVAL*' {
            Write-Out "    - Open devmgmt.msc -> Display adapters -> confirm dGPU status/code."
            Write-Out "    - Disable/re-enable the dGPU in Device Manager to restore it for next test."
            Write-Out "    - H1 test: repeat harness on AC power vs battery -- does behavior differ?"
            Write-Out "    - H2 test: safe-detach, clean contacts, firmly re-dock, reboot, re-run."
            Write-Out "    - Check powercfg /query for PCIe ASPM policy (reversible change candidate)."
        }
        'DRIVER_FAULT' {
            Write-Out "    - Compare driver version/publisher against Win10 baseline."
            Write-Out "    - If different, H3 confirmed -- plan certified driver reinstall (Risky, gated)."
        }
        'NO_FAILURE' {
            Write-Out "    - No action needed for this run."
            Write-Out "    - If this is Win11 pre-remediation, re-run to confirm intermittency."
        }
        default {
            Write-Out "    - Re-run harness to gather more data."
            Write-Out "    - Widen -MarginSeconds or check if relevant event providers are enabled."
        }
    }

    Write-Out ""
}

# --- Summary across all runs -------------------------------------------------

if ($selectedRuns.Count -gt 1) {
    Write-Out "==============================================================================="
    Write-Out " Summary: $($selectedRuns.Count) run(s) analyzed"
    $failures = @($selectedRuns | Where-Object { $_.Outcome -notmatch 'No Disconnection' }).Count
    Write-Out "   Disconnection events: $failures / $($selectedRuns.Count)"
    $pct = if ($selectedRuns.Count -gt 0) { [math]::Round(($failures / $selectedRuns.Count) * 100) } else { 0 }
    Write-Out "   Failure rate:         ${pct}%"
    Write-Out "==============================================================================="
}

if ($OutPath) {
    Write-Host ""
    Write-Host "Results also written to: $OutPath"
}
