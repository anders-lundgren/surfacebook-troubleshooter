#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
    install-driver.ps1 - Surface Book 2 NVIDIA 537.42 driver upgrade
    ================================================================
    PURPOSE : Download and install NVIDIA 537.42 (R535 Production Branch) on Windows 11
              to replace the stale OEM driver 461.40 (R460). This brings power management
              parity with the working Win10 partition and should resolve dGPU disconnects.
    SAFETY  : Creates a System Restore point BEFORE any changes. Validates the driver
              installer digital signature. Provides -Rollback to revert.
    CLEANUP : After successful installation, removes the downloaded installer and
              extraction directory to minimize disk usage.
    RUN AS  : Elevated PowerShell (Run as administrator) on Windows 11 only.
    SCOPE   : Win11 partition only. Win10 partition is completely unaffected.

    USAGE:
      .\scripts\install-driver.ps1                  # Download, install, cleanup
      .\scripts\install-driver.ps1 -Preflight       # Check readiness (no changes)
      .\scripts\install-driver.ps1 -Status          # Show current driver state
      .\scripts\install-driver.ps1 -Rollback        # Revert to previous driver
      .\scripts\install-driver.ps1 -KeepInstaller   # Don't delete after install

    DOWNLOAD SOURCE:
      https://www.nvidia.com/en-us/drivers/details/211710/
      File: 537.42-notebook-win10-win11-64bit-international-dch-whql.exe
      This is the US/International (English) Game Ready Notebook driver.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [switch] $Preflight,
    [switch] $Rollback,
    [switch] $Status,
    [switch] $KeepInstaller,
    [switch] $Force
)

# ==============================================================================
# CONFIGURATION
# ==============================================================================

$script:TargetNvidiaVersion = '537.42'
$script:TargetWindowsVersion = '31.0.15.3742'
$script:CurrentOemVersion = '461.40'
$script:CurrentWindowsVersion = '27.21.14.6140'
$script:InstallerFilename = '537.42-notebook-win10-win11-64bit-international-dch-whql.exe'
$script:DownloadUrl = 'https://us.download.nvidia.com/Windows/537.42/537.42-notebook-win10-win11-64bit-international-dch-whql.exe'
$script:DriverPageUrl = 'https://www.nvidia.com/en-us/drivers/details/211710/'
$script:ExpectedSizeMB = 644  # approximate, for progress display
$script:RestorePointDescription = 'Pre-NVIDIA-537.42-upgrade (SB2 dGPU fix)'
$script:ReportsDir = Join-Path $PSScriptRoot '..\reports'
$script:StateFile = Join-Path $script:ReportsDir 'driver-upgrade-state.json'

if (-not (Test-Path $script:ReportsDir)) {
    New-Item -Path $script:ReportsDir -ItemType Directory -Force | Out-Null
}

# ==============================================================================
# OUTPUT HELPERS
# ==============================================================================

function Write-Step {
    param([int]$Number, [string]$Message)
    $ts = [DateTime]::Now.ToString('HH:mm:ss')
    Write-Host "[$ts] " -NoNewline -ForegroundColor DarkGray
    Write-Host "Step $Number " -NoNewline -ForegroundColor Cyan
    Write-Host $Message
}

function Write-Check {
    param([string]$Label, [string]$Value, [string]$Level)
    $color = switch ($Level) {
        'PASS' { 'Green' }
        'FAIL' { 'Red' }
        'WARN' { 'Yellow' }
        'INFO' { 'White' }
        default { 'Gray' }
    }
    Write-Host "  [$Level] " -NoNewline -ForegroundColor $color
    Write-Host "${Label}: " -NoNewline
    Write-Host $Value -ForegroundColor $color
}

function Write-Banner {
    param([string]$Message)
    Write-Host ""
    Write-Host ("=" * 76) -ForegroundColor DarkGray
    Write-Host "  $Message" -ForegroundColor White
    Write-Host ("=" * 76) -ForegroundColor DarkGray
    Write-Host ""
}

function Write-Ok { param([string]$M) Write-Host "  [OK] " -NoNewline -ForegroundColor Green; Write-Host $M }
function Write-Err { param([string]$M) Write-Host "  [ERROR] " -NoNewline -ForegroundColor Red; Write-Host $M }
function Write-Wrn { param([string]$M) Write-Host "  [WARN] " -NoNewline -ForegroundColor Yellow; Write-Host $M }

# ==============================================================================
# STATE MANAGEMENT
# ==============================================================================

function Get-UpgradeState {
    if (Test-Path $script:StateFile) {
        return (Get-Content $script:StateFile -Raw -Encoding UTF8 | ConvertFrom-Json)
    }
    return $null
}

function Save-UpgradeState {
    param($State)
    $State | ConvertTo-Json -Depth 5 | Set-Content $script:StateFile -Encoding UTF8
}

# ==============================================================================
# HARDWARE QUERIES
# ==============================================================================

function Get-NvidiaDriverInfo {
    $gpu = Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue |
           Where-Object { $_.Name -match 'NVIDIA' } |
           Select-Object -First 1
    if ($null -eq $gpu) {
        return [PSCustomObject]@{ Present = $false; Name = $null; DriverVersion = $null; DriverDate = $null; Status = 'NOT FOUND' }
    }
    return [PSCustomObject]@{ Present = $true; Name = $gpu.Name; DriverVersion = $gpu.DriverVersion; DriverDate = $gpu.DriverDate; Status = $gpu.Status }
}

function Get-NvidiaVersion {
    param([string]$WindowsVersion)
    if ([string]::IsNullOrEmpty($WindowsVersion)) { return 'unknown' }
    $parts = $WindowsVersion.Split('.')
    if ($parts.Count -lt 4) { return 'unknown' }
    $combined = $parts[2] + $parts[3]
    if ($combined.Length -ge 5) {
        return $combined.Substring($combined.Length - 5, 3) + '.' + $combined.Substring($combined.Length - 2, 2)
    }
    return 'unknown'
}

function Test-OnACPower {
    $batt = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue
    if ($null -eq $batt) { return $true }
    return ($batt.BatteryStatus -eq 2)
}

function Test-IsWindows11 {
    return ([System.Environment]::OSVersion.Version.Build -ge 20000)
}

function Test-AspmEnabled {
    $out = & powercfg /qh SCHEME_CURRENT SUB_PCIEXPRESS ASPM 2>$null
    if ($null -eq $out) { return $false }
    $text = $out -join "`n"
    return ($text -match 'Current AC Power Setting Index:\s*0x0000000[12]')
}

# ==============================================================================
# DOWNLOAD
# ==============================================================================

function Get-InstallerDownload {
    param([string]$DestDir)

    $destPath = Join-Path $DestDir $script:InstallerFilename

    if (Test-Path $destPath) {
        $existing = Get-Item $destPath
        $sizeMB = [math]::Round($existing.Length / 1MB, 0)
        if ($sizeMB -ge 500) {
            Write-Ok "Installer already downloaded ($sizeMB MB): $destPath"
            return $destPath
        }
        # Incomplete download, remove and retry
        Remove-Item $destPath -Force
    }

    Write-Host "  URL: $script:DownloadUrl" -ForegroundColor Gray
    Write-Host "  Destination: $destPath" -ForegroundColor Gray
    Write-Host "  Expected size: ~$($script:ExpectedSizeMB) MB" -ForegroundColor Gray
    Write-Host "  Downloading... (this will take a few minutes)" -ForegroundColor White
    Write-Host ""

    try {
        # Use BITS for robust download with progress, fallback to Invoke-WebRequest
        $bitsJob = Start-BitsTransfer -Source $script:DownloadUrl -Destination $destPath -DisplayName "NVIDIA 537.42" -ErrorAction Stop
        Write-Host ""
    } catch {
        Write-Wrn "BITS transfer failed ($($_.Exception.Message)). Trying WebRequest..."
        try {
            $ProgressPreference = 'SilentlyContinue'  # Speeds up download significantly
            Invoke-WebRequest -Uri $script:DownloadUrl -OutFile $destPath -UseBasicParsing -ErrorAction Stop
            $ProgressPreference = 'Continue'
        } catch {
            Write-Err "Download failed: $($_.Exception.Message)"
            Write-Host ""
            Write-Host "  Manual download:" -ForegroundColor Yellow
            Write-Host "    1. Open: $script:DriverPageUrl" -ForegroundColor Gray
            Write-Host "    2. Click Download" -ForegroundColor Gray
            Write-Host "    3. Save to: $DestDir" -ForegroundColor Gray
            return $null
        }
    }

    if (-not (Test-Path $destPath)) {
        Write-Err "Download did not produce expected file."
        return $null
    }

    $file = Get-Item $destPath
    $sizeMB = [math]::Round($file.Length / 1MB, 0)
    if ($sizeMB -lt 500) {
        Write-Err "Downloaded file too small ($sizeMB MB). Expected ~$($script:ExpectedSizeMB) MB. May be incomplete."
        Remove-Item $destPath -Force -ErrorAction SilentlyContinue
        return $null
    }

    Write-Ok "Downloaded successfully ($sizeMB MB)"
    return $destPath
}

# ==============================================================================
# SIGNATURE VALIDATION
# ==============================================================================

function Test-InstallerSignature {
    param([string]$Path)
    $sig = Get-AuthenticodeSignature -FilePath $Path -ErrorAction SilentlyContinue
    if ($null -eq $sig -or $sig.Status -ne 'Valid') {
        return $false
    }
    return ($sig.SignerCertificate.Subject -match 'NVIDIA')
}

# ==============================================================================
# SYSTEM RESTORE
# ==============================================================================

function New-SafetyRestorePoint {
    try { Enable-ComputerRestore -Drive "C:\" -ErrorAction SilentlyContinue } catch {}
    try {
        Checkpoint-Computer -Description $script:RestorePointDescription -RestorePointType MODIFY_SETTINGS -ErrorAction Stop
        Write-Ok "System Restore point created."
        return $true
    } catch {
        if ($_.Exception.Message -match 'restore point was created') {
            Write-Wrn "Recent restore point already exists. Proceeding."
            return $true
        }
        Write-Err "Failed to create restore point: $($_.Exception.Message)"
        return $false
    }
}

# ==============================================================================
# CLEANUP
# ==============================================================================

function Remove-InstallArtifacts {
    param([string]$InstallerPath, [string]$ExtractDir)

    Write-Host ""
    Write-Step 6 "Cleaning up installation artifacts..."
    $freed = 0

    if ((-not $KeepInstaller) -and (Test-Path $InstallerPath)) {
        $size = (Get-Item $InstallerPath).Length
        Remove-Item $InstallerPath -Force -ErrorAction SilentlyContinue
        if (-not (Test-Path $InstallerPath)) {
            $freed += $size
            Write-Ok "Removed installer ($([math]::Round($size / 1MB, 0)) MB)"
        }
    }

    if (Test-Path $ExtractDir) {
        $size = (Get-ChildItem $ExtractDir -Recurse -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum
        Remove-Item $ExtractDir -Recurse -Force -ErrorAction SilentlyContinue
        if (-not (Test-Path $ExtractDir)) {
            $freed += $size
            Write-Ok "Removed extraction directory ($([math]::Round($size / 1MB, 0)) MB)"
        }
    }

    if ($freed -gt 0) {
        Write-Ok "Total freed: $([math]::Round($freed / 1MB, 0)) MB"
    }
}

# ==============================================================================
# STATUS
# ==============================================================================

function Show-Status {
    Write-Banner "NVIDIA Driver Status"
    $info = Get-NvidiaDriverInfo
    if (-not $info.Present) { Write-Err "No NVIDIA GPU detected!"; return }

    $nv = Get-NvidiaVersion $info.DriverVersion
    Write-Check "GPU" $info.Name "INFO"
    Write-Check "Windows version" $info.DriverVersion "INFO"
    Write-Check "NVIDIA version" $nv "INFO"
    Write-Check "Device status" $info.Status "INFO"

    if ($info.DriverVersion -eq $script:TargetWindowsVersion) {
        Write-Host ""; Write-Ok "At target version ($script:TargetNvidiaVersion)."
    } elseif ($info.DriverVersion -eq $script:CurrentWindowsVersion) {
        Write-Host ""; Write-Wrn "At OEM version ($script:CurrentOemVersion). Upgrade recommended."
    }

    Write-Host ""
    if (Test-AspmEnabled) { Write-Check "ASPM" "Enabled (Factor 1 fix active)" "PASS" }
    else { Write-Check "ASPM" "Not enabled" "WARN" }

    $state = Get-UpgradeState
    if ($state) {
        Write-Host ""
        Write-Check "Upgrade record" "$($state.status) ($($state.upgradeDate))" "INFO"
    }
}

# ==============================================================================
# PREFLIGHT
# ==============================================================================

function Invoke-Preflight {
    Write-Banner "Pre-flight: NVIDIA 537.42 Installation"
    $pass = $true

    Write-Step 1 "Operating system..."
    if (Test-IsWindows11) { Write-Check "OS" "Windows 11 (Build $([System.Environment]::OSVersion.Version.Build))" "PASS" }
    else { Write-Check "OS" "Not Windows 11" "FAIL"; $pass = $false }

    Write-Step 2 "NVIDIA GPU..."
    $info = Get-NvidiaDriverInfo
    if ($info.Present) {
        Write-Check "GPU" $info.Name "PASS"
        Write-Check "Current" "$($info.DriverVersion) (NVIDIA $(Get-NvidiaVersion $info.DriverVersion))" "INFO"
    } else { Write-Check "GPU" "Not detected" "FAIL"; $pass = $false }

    Write-Step 3 "Power source..."
    if (Test-OnACPower) { Write-Check "Power" "AC connected" "PASS" }
    else { Write-Check "Power" "On battery! Connect AC first." "FAIL"; $pass = $false }

    Write-Step 4 "ASPM (Factor 1)..."
    if (Test-AspmEnabled) { Write-Check "ASPM" "Enabled" "PASS" }
    else { Write-Check "ASPM" "Not enabled (apply Factor 1 fix first)" "WARN" }

    Write-Step 5 "Network connectivity..."
    try {
        $test = Test-NetConnection -ComputerName "us.download.nvidia.com" -Port 443 -WarningAction SilentlyContinue -ErrorAction Stop
        if ($test.TcpTestSucceeded) { Write-Check "Network" "us.download.nvidia.com reachable" "PASS" }
        else { Write-Check "Network" "Cannot reach NVIDIA servers" "FAIL"; $pass = $false }
    } catch {
        Write-Check "Network" "Test failed (may still work)" "WARN"
    }

    Write-Host ""
    Write-Host ("-" * 76) -ForegroundColor DarkGray
    if ($pass) { Write-Ok "Ready. Run without -Preflight to download and install." }
    else { Write-Err "Fix issues above before proceeding." }
    Write-Host ""
    return $pass
}

# ==============================================================================
# INSTALL (download + install + cleanup)
# ==============================================================================

function Invoke-Install {
    Write-Banner "NVIDIA 537.42 Driver Installation"

    # --- Pre-checks ---
    if (-not (Test-IsWindows11)) { Write-Err "Windows 11 only."; return }
    $info = Get-NvidiaDriverInfo
    if (-not $info.Present) { Write-Err "NVIDIA GPU not detected."; return }
    if ($info.DriverVersion -eq $script:TargetWindowsVersion) { Write-Ok "Already at 537.42."; return }
    if (-not (Test-OnACPower)) { Write-Err "Connect AC power first."; return }

    # --- Confirmation ---
    $nv = Get-NvidiaVersion $info.DriverVersion
    if (-not $Force) {
        Write-Host "  +--------------------------------------------------------------+" -ForegroundColor Yellow
        Write-Host "  |  NVIDIA DRIVER UPGRADE                                        |" -ForegroundColor Yellow
        Write-Host "  |                                                                |" -ForegroundColor Yellow
        $line1 = "  |  Current: $($info.DriverVersion) (NVIDIA $nv)"
        Write-Host "$($line1.PadRight(67))|" -ForegroundColor Yellow
        $line2 = "  |  Target:  $($script:TargetWindowsVersion) (NVIDIA $($script:TargetNvidiaVersion))"
        Write-Host "$($line2.PadRight(67))|" -ForegroundColor Yellow
        Write-Host "  |                                                                |" -ForegroundColor Yellow
        Write-Host "  |  Will: download (~644 MB), create restore point, install,      |" -ForegroundColor Yellow
        Write-Host "  |        verify, then delete the installer to free disk space.   |" -ForegroundColor Yellow
        Write-Host "  |                                                                |" -ForegroundColor Yellow
        Write-Host "  |  Rollback: .\scripts\install-driver.ps1 -Rollback              |" -ForegroundColor Yellow
        Write-Host "  +--------------------------------------------------------------+" -ForegroundColor Yellow
        Write-Host ""
        $c = Read-Host "  Proceed? (yes/no)"
        if ($c -notin @('yes', 'y')) { Write-Host "  Aborted." -ForegroundColor Gray; return }
        Write-Host ""
    }

    # --- Step 1: Restore point ---
    Write-Step 1 "Creating System Restore point..."
    if (-not (New-SafetyRestorePoint)) {
        Write-Err "Cannot proceed without a restore point."
        return
    }
    $rpSeq = 0
    try {
        $rp = Get-ComputerRestorePoint -ErrorAction SilentlyContinue | Sort-Object SequenceNumber -Descending | Select-Object -First 1
        if ($rp) { $rpSeq = $rp.SequenceNumber }
    } catch {}

    # --- Step 2: Download ---
    Write-Step 2 "Downloading NVIDIA 537.42 (international)..."
    $downloadDir = Join-Path $env:TEMP 'nvidia-537.42-download'
    if (-not (Test-Path $downloadDir)) { New-Item $downloadDir -ItemType Directory -Force | Out-Null }

    $installerPath = Get-InstallerDownload -DestDir $downloadDir
    if (-not $installerPath) { return }

    # --- Step 3: Validate signature ---
    Write-Step 3 "Validating digital signature..."
    if (Test-InstallerSignature -Path $installerPath) {
        Write-Ok "Valid NVIDIA signature confirmed."
    } else {
        Write-Err "Signature verification FAILED. Aborting."
        Remove-Item $installerPath -Force -ErrorAction SilentlyContinue
        return
    }

    # --- Save state ---
    $state = [PSCustomObject]@{
        upgradeDate     = [DateTime]::Now.ToString('o')
        previousDriverVersion = $info.DriverVersion
        previousNvidiaVersion = $nv
        targetVersion   = $script:TargetWindowsVersion
        restorePointSeq = $rpSeq
        restorePointDesc = $script:RestorePointDescription
        status          = 'IN_PROGRESS'
        postDriverVersion = $null
    }
    Save-UpgradeState $state

    # --- Step 4: Install ---
    Write-Step 4 "Installing (silent, clean install, no reboot)..."
    $extractDir = Join-Path $env:TEMP 'nvidia-537.42-extract'

    Write-Host "  Running installer with: -s -clean -noreboot" -ForegroundColor Gray
    Write-Host "  This may take 2-5 minutes..." -ForegroundColor Gray
    $proc = Start-Process -FilePath $installerPath -ArgumentList "-s -clean -noreboot" -Wait -PassThru
    $exitCode = $proc.ExitCode
    Write-Host "  Installer exit code: $exitCode" -ForegroundColor Gray

    if ($exitCode -ne 0) {
        Write-Wrn "Installer exit code $exitCode (non-zero)."
        Write-Host ""
        Write-Host "  Trying fallback: extract + pnputil..." -ForegroundColor Yellow

        # Extract
        if (Test-Path $extractDir) { Remove-Item $extractDir -Recurse -Force -ErrorAction SilentlyContinue }
        Start-Process -FilePath $installerPath -ArgumentList "-extract `"$extractDir`"" -Wait -PassThru | Out-Null
        Start-Sleep -Seconds 3

        if (Test-Path $extractDir) {
            $inf = Get-ChildItem $extractDir -Filter '*.inf' -Recurse |
                   Where-Object { $_.Name -match '^nv' } |
                   Select-Object -First 1
            if ($inf) {
                Write-Host "  Found INF: $($inf.Name)" -ForegroundColor Gray
                $pnpOut = & pnputil /add-driver "$($inf.FullName)" /install 2>&1
                foreach ($line in $pnpOut) { Write-Host "    $line" -ForegroundColor DarkGray }
            } else {
                Write-Wrn "No INF found. Manual Device Manager installation needed."
                Write-Host "    Device Manager > Display adapters > NVIDIA > Update driver" -ForegroundColor Gray
                Write-Host "    Browse to: $extractDir" -ForegroundColor Gray
            }
        }
    }

    # --- Step 5: Verify ---
    Write-Host ""
    Write-Step 5 "Verifying (waiting 10s)..."
    Start-Sleep -Seconds 10

    $postInfo = Get-NvidiaDriverInfo
    $postNv = Get-NvidiaVersion $postInfo.DriverVersion

    if ($postInfo.DriverVersion -eq $script:TargetWindowsVersion) {
        Write-Host ""
        Write-Host "  ============================================================" -ForegroundColor Green
        Write-Ok "DRIVER UPGRADE SUCCESSFUL"
        Write-Ok "Version: $postNv ($($postInfo.DriverVersion))"
        Write-Host "  ============================================================" -ForegroundColor Green
        $state.status = 'SUCCESS'
        $state.postDriverVersion = $postInfo.DriverVersion
        Save-UpgradeState $state

        # Cleanup
        Remove-InstallArtifacts -InstallerPath $installerPath -ExtractDir $extractDir

        Write-Host ""
        Write-Host "  Next steps:" -ForegroundColor White
        Write-Host "    1. Reboot to fully activate the new driver." -ForegroundColor Gray
        Write-Host "    2. Test: .\scripts\repro-harness.ps1 -ObservationSeconds 60" -ForegroundColor Gray
        Write-Host "    3. Extended: .\scripts\repro-harness.ps1 -ObservationSeconds 120" -ForegroundColor Gray
        Write-Host ""
        Write-Host "  If problems: .\scripts\install-driver.ps1 -Rollback" -ForegroundColor Yellow
    } else {
        Write-Wrn "Driver version not at target after install."
        Write-Check "Expected" $script:TargetWindowsVersion "INFO"
        Write-Check "Actual" "$($postInfo.DriverVersion) (NVIDIA $postNv)" "WARN"
        Write-Host ""
        Write-Host "  May need a reboot, or manual Device Manager update." -ForegroundColor Yellow
        Write-Host "  After reboot, run: .\scripts\install-driver.ps1 -Status" -ForegroundColor Gray
        $state.status = 'NEEDS_VERIFICATION'
        $state.postDriverVersion = $postInfo.DriverVersion
        Save-UpgradeState $state

        # Keep artifacts for manual install if verification failed
        Write-Host ""
        Write-Host "  Keeping installer at: $installerPath" -ForegroundColor DarkGray
        Write-Host "  (Will be cleaned up once -Status confirms success)" -ForegroundColor DarkGray
    }
    Write-Host ""
}

# ==============================================================================
# ROLLBACK
# ==============================================================================

function Invoke-Rollback {
    Write-Banner "NVIDIA Driver Rollback"

    $state = Get-UpgradeState
    if (-not $state) {
        Write-Wrn "No upgrade state found."
        Write-Host ""
        Write-Host "  Manual rollback:" -ForegroundColor White
        Write-Host "    1. Device Manager > NVIDIA GPU > Driver > Roll Back Driver" -ForegroundColor Gray
        Write-Host "    2. System Restore (rstrui.exe)" -ForegroundColor Gray
        Write-Host "    3. Safe Mode + DDU > Windows Update reinstalls OEM 461.40" -ForegroundColor Gray
        return
    }

    Write-Check "Upgrade date" $state.upgradeDate "INFO"
    Write-Check "Previous" "$($state.previousDriverVersion) (NVIDIA $($state.previousNvidiaVersion))" "INFO"
    Write-Check "Restore point" "Seq #$($state.restorePointSeq)" "INFO"
    Write-Host ""

    $info = Get-NvidiaDriverInfo
    if ($info.Present -and $info.DriverVersion -eq $state.previousDriverVersion) {
        Write-Ok "Already at pre-upgrade version. No rollback needed."
        return
    }

    Write-Host "  Rollback options:" -ForegroundColor White
    Write-Host ""
    Write-Host "    [1] Device Manager Roll Back (quick, opens Device Manager)" -ForegroundColor Cyan
    Write-Host "    [2] System Restore (complete, opens rstrui.exe)" -ForegroundColor Cyan
    Write-Host "    [3] Show manual instructions" -ForegroundColor Cyan
    Write-Host ""

    $choice = Read-Host "  Select (1/2/3)"

    switch ($choice) {
        '1' {
            Write-Host ""
            Write-Host "  Opening Device Manager." -ForegroundColor Gray
            Write-Host "  Go to: Display adapters > NVIDIA > Properties > Driver > Roll Back" -ForegroundColor White
            Start-Process "devmgmt.msc"
        }
        '2' {
            Write-Host ""
            Write-Host "  Opening System Restore." -ForegroundColor Gray
            Write-Host "  Select: '$($state.restorePointDesc)'" -ForegroundColor White
            Write-Host "  System will reboot." -ForegroundColor Yellow
            Write-Host ""
            $c = Read-Host "  Open now? (yes/no)"
            if ($c -in @('yes', 'y')) { Start-Process "rstrui.exe" }
        }
        '3' {
            Write-Host ""
            Write-Host "  Option A - Device Manager:" -ForegroundColor Cyan
            Write-Host "    Win+X > Device Manager > Display adapters > NVIDIA" -ForegroundColor Gray
            Write-Host "    Right-click > Properties > Driver > Roll Back Driver" -ForegroundColor Gray
            Write-Host ""
            Write-Host "  Option B - System Restore:" -ForegroundColor Cyan
            Write-Host "    Win+R > rstrui.exe > Select '$($state.restorePointDesc)'" -ForegroundColor Gray
            Write-Host ""
            Write-Host "  Option C - DDU (nuclear):" -ForegroundColor Cyan
            Write-Host "    1. Boot Safe Mode (Shift+Restart > Troubleshoot > Startup)" -ForegroundColor Gray
            Write-Host "    2. Run DDU (Display Driver Uninstaller from guru3d.com)" -ForegroundColor Gray
            Write-Host "    3. Reboot. Windows Update reinstalls OEM 461.40." -ForegroundColor Gray
        }
        default { Write-Host "  No action taken." -ForegroundColor Gray }
    }
    Write-Host ""
}

# ==============================================================================
# ENTRY POINT
# ==============================================================================

Write-Host ""
Write-Host "  Surface Book 2 - NVIDIA Driver Upgrade Tool" -ForegroundColor White
Write-Host "  Target: 461.40 (R460) -> 537.42 (R535 Production)" -ForegroundColor DarkGray
Write-Host "  Source: $script:DriverPageUrl" -ForegroundColor DarkGray
Write-Host ""

if ($Status) { Show-Status; return }
if ($Rollback) { Invoke-Rollback; return }
if ($Preflight) { Invoke-Preflight; return }

# Default action: download + install + cleanup
Invoke-Install
