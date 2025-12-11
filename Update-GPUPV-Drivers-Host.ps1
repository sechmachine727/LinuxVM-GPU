<#
.SYNOPSIS
    Automated GPU-PV Driver Update Script for Hyper-V Host
.DESCRIPTION
    This script automates the process of: 
    - Selecting a Hyper-V VM (with GPU-PV enabled)
    - Detecting the Host GPU and finding the latest drivers
    - Staging the drivers and WSL libraries
    - Copying files to the guest
    - Triggering the guest-side update script
.NOTES
    Must be run as Administrator on the Hyper-V host
#>

#Requires -RunAsAdministrator

$ErrorActionPreference = "Stop"

Write-Host "========================================" -ForegroundColor Cyan
Write-Host "  GPU-PV Driver Update Script (Host)" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""

# --- Helpers (Ported from Setup-GPUPV-Host.ps1) ---

function Select-VM {
    $vms = Get-VM | Where-Object { $_.State -in @('Off','Running') }
    if (-not $vms -or $vms.Count -eq 0) { throw "No VMs found" }
    
    # Filter for VMs that likely have GPU-PV (optional check)
    $gpuVms = @()
    foreach ($vm in $vms) {
        if (Get-VMGpuPartitionAdapter -VMName $vm.Name -ErrorAction SilentlyContinue) {
            $gpuVms += $vm
        }
    }

    if ($gpuVms.Count -gt 0) {
        Write-Host "VMs with GPU-PV enabled:" -ForegroundColor Green
        $targetList = $gpuVms
    } else {
        Write-Host "No VMs with GPU-PV detected. Showing all VMs:" -ForegroundColor Yellow
        $targetList = $vms
    }

    for ($i = 0; $i -lt $targetList.Count; $i++) { 
        Write-Host "[$i] $($targetList[$i].Name) - State: $($targetList[$i].State)" 
    }
    
    $selection = Read-Host "Select VM number"
    if ($selection -match '^\d+$' -and [int]$selection -lt $targetList.Count) { return $targetList[[int]$selection] }
    throw "Invalid VM selection"
}

$script:PnpDisplayDevices = $null
function Get-PnpDisplayCache {
    if ($null -ne $script:PnpDisplayDevices) { return $script:PnpDisplayDevices }
    try { $script:PnpDisplayDevices = Get-PnpDevice -Class Display -ErrorAction SilentlyContinue } catch { $script:PnpDisplayDevices = @() }
    return $script:PnpDisplayDevices
}

function Get-GPUVendorFromDevice {
    param([Parameter(Mandatory)]$Gpu)
    $name = $Gpu.Name
    $instance = if ($Gpu.PSObject.Properties.Name -contains 'InstancePath' -and $Gpu.InstancePath) { $Gpu.InstancePath } else { $name }
    $vendorId = $null
    if ($instance -match 'VEN_([0-9A-Fa-f]{4})') { $vendorId = $matches[1].ToUpper() }
    if (-not $vendorId) {
        $pnp = Get-PnpDisplayCache
        $match = $pnp | Where-Object { $_.InstanceId -match 'VEN_([0-9A-F]{4})' } | Select-Object -First 1
        if ($match -and $match.InstanceId -match 'VEN_([0-9A-F]{4})') { $vendorId = $matches[1].ToUpper() }
    }
    switch ($vendorId) {
        '10DE' { 'NVIDIA' }
        '1002' { 'AMD' }
        '1022' { 'AMD' }
        '8086' { 'Intel' }
        default {
            if     ($instance -match 'VEN_10DE')          { 'NVIDIA' }
            elseif ($instance -match 'VEN_1002|VEN_1022') { 'AMD' }
            elseif ($instance -match 'VEN_8086')          { 'Intel' }
            elseif ($name -match 'NVIDIA')                { 'NVIDIA' }
            elseif ($name -match 'AMD|Radeon')            { 'AMD' }
            elseif ($name -match 'Intel')                 { 'Intel' }
            else                                          { 'Unknown' }
        }
    }
}

function Select-GPU {
    $gpus = Get-VMHostPartitionableGpu
    if (-not $gpus -or $gpus.Count -eq 0) { throw "No partitionable GPUs found" }
    # Auto-select if only one
    if ($gpus.Count -eq 1) { return $gpus[0] }

    Write-Host "Available GPUs:" -ForegroundColor Yellow
    for ($i = 0; $i -lt $gpus.Count; $i++) {
        Write-Host "[$i] $($gpus[$i].Name)" -ForegroundColor White
    }
    $selection = Read-Host "Select GPU number (for driver detection)"
    if ($selection -match '^\d+$' -and [int]$selection -lt $gpus.Count) { return $gpus[[int]$selection] }
    throw "Invalid GPU selection"
}

function Find-DriverFolder {
    param([string]$Vendor)
    $repoPath = "C:\Windows\System32\DriverStore\FileRepository"
    $patternsByVendor = @{ 'NVIDIA' = @('nv*.inf'); 'AMD' = @('u*.inf','ati*.inf'); 'Intel' = @('iigd*.inf') }
    $patterns = if ($patternsByVendor.ContainsKey($Vendor)) { $patternsByVendor[$Vendor] } else { @('nv*.inf','u*.inf','iigd*.inf') }

    Write-Host "Searching for $Vendor drivers..." -ForegroundColor Yellow
    $candidates = @()
    # WMI-installed display drivers
    try {
        $installedDrivers = Get-CimInstance -ClassName Win32_VideoController | Select-Object -ExpandProperty InstalledDisplayDrivers -ErrorAction Stop
        foreach ($drv in $installedDrivers) {
            $paths = ($drv -split ',' | ForEach-Object { $_.Trim() }) | Where-Object { $_ }
            foreach ($p in $paths) {
                if ($p -match 'FileRepository') {
                    $folderPath = Split-Path $p -Parent
                    foreach ($pat in $patterns) {
                        $prefix = ($pat -replace '\\.inf$','') -replace '\*',''
                        if ($folderPath -like "*$prefix*") {
                            $size = (Get-ChildItem -Path $folderPath -Recurse | Measure-Object -Property Length -Sum).Sum
                            $candidates += [PSCustomObject]@{ Path = $folderPath; Size = $size; Source = 'WMI' }
                        }
                    }
                }
            }
        }
    } catch {}

    # FileRepository scan
    foreach ($pattern in $patterns) {
        Get-ChildItem -Path $repoPath -Filter $pattern -Recurse -ErrorAction SilentlyContinue | ForEach-Object {
            $folder = $_.Directory
            $size = (Get-ChildItem -Path $folder.FullName -Recurse | Measure-Object -Property Length -Sum).Sum
            $candidates += [PSCustomObject]@{ Path = $folder.FullName; Size = $size; Source = 'FileRepository' }
        }
    }

    return $candidates | Sort-Object Size -Descending | Select-Object -First 1
}

function Export-DriversAndLibs {
    param([string]$DriverFolder)
    Write-Host "Preparing staging folder with drivers and WSL libs..." -ForegroundColor Yellow
    $stagingDir = "$env:TEMP\GPUPV_Staging_Update"
    if (Test-Path $stagingDir) { Remove-Item -Path $stagingDir -Recurse -Force }
    New-Item -ItemType Directory -Path $stagingDir | Out-Null
    New-Item -ItemType Directory -Path "$stagingDir\drivers" | Out-Null
    New-Item -ItemType Directory -Path "$stagingDir\lib" | Out-Null
    Write-Host "Copying drivers from $DriverFolder" -ForegroundColor Gray
    # Copy contents of driver folder (not the folder itself)
    Copy-Item -Path (Join-Path $DriverFolder '*') -Destination "$stagingDir\drivers" -Recurse -Force
    $wslLibPaths = @("C:\Windows\System32\lxss\lib", "C:\Program Files\WSL\lib")
    foreach ($path in $wslLibPaths) { if (Test-Path $path) { Write-Host "Copying WSL libs from $path" -ForegroundColor Gray; Copy-Item -Path "$path\*" -Destination "$stagingDir\lib" -Recurse -Force } }
    return $stagingDir
}

function Get-VMIPv4 {
    param([string]$VMName)
    $vmIp = $null; $retry = 0
    while (-not $vmIp -and $retry -lt 10) {
        $adapter = Get-VMNetworkAdapter -VMName $VMName
        $vmIp = $adapter.IPAddresses | Where-Object { $_ -match '^\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}$' } | Select-Object -First 1
        if (-not $vmIp) { Start-Sleep -Seconds 3; $retry++ }
    }
    return $vmIp
}

function Copy-And-RunUpdate {
    param(
        [string]$StagingDir,
        [string]$VMName,
        [string]$GuestUser
    )

    Write-Host "Ensuring VM $VMName is running..." -ForegroundColor Yellow
    $vm = Get-VM -Name $VMName
    if ($vm.State -ne 'Running') {
        Write-Host "Starting VM $VMName" -ForegroundColor Gray
        Start-VM -Name $VMName
        Write-Host "Waiting for VM to acquire IP..." -ForegroundColor Gray
        Start-Sleep -Seconds 15
    }
    Write-Host "Getting VM IP address..." -ForegroundColor Yellow
    $vmIp = Get-VMIPv4 -VMName $VMName
    if (-not $vmIp) { $vmIp = Read-Host "Enter VM IP address" }
    if (-not $GuestUser) { $GuestUser = Read-Host "Enter SSH Username" }
    if (-not $vmIp -or -not $GuestUser) { return }

    if (-not (Get-Command scp -ErrorAction SilentlyContinue)) { Write-Host "SCP not found; skipping transfer" -ForegroundColor Yellow; return }
    
    Write-Host "Copying staged files to $GuestUser@$vmIp via scp..." -ForegroundColor Yellow
    $remoteStaging = "gpupv-staging"
    
    # Ensure remote dir exists
    ssh -o StrictHostKeyChecking=no "$GuestUser@$vmIp" "mkdir -p '$remoteStaging'" | Out-Null
    
    Write-Host "Uploading drivers..." -ForegroundColor Gray
    scp -o StrictHostKeyChecking=no -r "$StagingDir\drivers" "$GuestUser@$vmIp`:'$remoteStaging/'"
    
    Write-Host "Uploading libs..." -ForegroundColor Gray
    scp -o StrictHostKeyChecking=no -r "$StagingDir\lib" "$GuestUser@$vmIp`:'$remoteStaging/'"
    
    # Upload the update script
    $scriptName = "update-gpupv-drivers-guest.sh"
    $scriptPath = Join-Path $PSScriptRoot $scriptName
    if (Test-Path $scriptPath) { 
        Write-Host "Uploading $scriptName" -ForegroundColor Gray
        scp -o StrictHostKeyChecking=no "$scriptPath" "$GuestUser@$vmIp`:'$remoteStaging/'" 
    } else {
        Write-Host "Warning: $scriptName not found in current directory!" -ForegroundColor Red
        Write-Host "Tip: Ensure $scriptName is located next to this host script (in the same folder)." -ForegroundColor Yellow
        return
    }

    $runRemote = Read-Host "Execute guest update script now? (Y/N)"
    if ($runRemote -match '^[Yy]$') {
        Write-Host "Running $scriptName remotely (sudo)..." -ForegroundColor Yellow
        ssh -o StrictHostKeyChecking=no -t "$GuestUser@$vmIp" "chmod +x ~/'$remoteStaging'/'$scriptName' && sudo ~/'$remoteStaging'/'$scriptName'"
        
        if ($LASTEXITCODE -eq 0) { 
            Write-Host "Guest update completed successfully!" -ForegroundColor Green
            try { Remove-Item -Path $StagingDir -Recurse -Force } catch {} 
        } else { 
            Write-Host "Guest update reported an error." -ForegroundColor Red 
        }
    }
}

# --- Main Script ---

Write-Host "Step 1: Select Virtual Machine to Update" -ForegroundColor Cyan
$selectedVM = Select-VM
Write-Host "Selected VM: $($selectedVM.Name)" -ForegroundColor Green

Write-Host "Step 2: Detect Host GPU Drivers" -ForegroundColor Cyan
$selectedGPU = Select-GPU
$selectedVendor = Get-GPUVendorFromDevice -Gpu $selectedGPU
Write-Host "Detected Vendor: $selectedVendor" -ForegroundColor Gray

$driver = Find-DriverFolder -Vendor $selectedVendor
if (-not $driver) { 
    $driverPath = Read-Host "Enter the full path to your GPU driver folder" 
} else { 
    $driverPath = $driver.Path
    Write-Host "Found Driver Package: $driverPath" -ForegroundColor Green
    try { Write-Host "Size: $([math]::Round($driver.Size / 1MB, 2)) MB" -ForegroundColor Gray } catch {}
}

if (-not $driverPath -or -not (Test-Path $driverPath)) { throw "Driver folder not found: $driverPath" }

Write-Host "Step 3: Stage Files" -ForegroundColor Cyan
$stagingDir = Export-DriversAndLibs -DriverFolder $driverPath
Write-Host "Files staged at: $stagingDir" -ForegroundColor Yellow

Write-Host "Step 4: Transfer and Update" -ForegroundColor Cyan
$sshUser = Read-Host "Enter SSH Username (leave blank to skip transfer)"
if (-not [string]::IsNullOrWhiteSpace($sshUser)) { 
    # Quick check for OpenSSH client availability
    if (-not (Get-Command ssh -ErrorAction SilentlyContinue)) { Write-Host "OpenSSH client not found on host. Install 'OpenSSH Client' optional feature or use manual copy." -ForegroundColor Yellow }
    Copy-And-RunUpdate -StagingDir $stagingDir -VMName $selectedVM.Name -GuestUser $sshUser 
} else {
    Write-Host "Skipping transfer. Files available at: $stagingDir" -ForegroundColor Yellow
}

Write-Host "Done." -ForegroundColor Cyan
