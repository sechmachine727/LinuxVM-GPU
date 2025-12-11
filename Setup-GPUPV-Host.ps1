<#
.SYNOPSIS
    Automated GPU-PV setup script for Hyper-V host
.DESCRIPTION
    This script automates the process of: 
    - Selecting a Hyper-V VM
    - Selecting a GPU to assign
    - Copying required files to the guest
    - Configuring GPU partitioning
. NOTES
    Must be run as Administrator on the Hyper-V host
#>

#Requires -RunAsAdministrator

$ErrorActionPreference = "Stop"

Write-Host "========================================" -ForegroundColor Cyan
Write-Host "  GPU-PV Host Setup Script" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""

# --- Helpers ---

function Select-VM {
    $vms = Get-VM | Where-Object { $_.State -in @('Off','Running') }
    if (-not $vms -or $vms.Count -eq 0) { throw "No VMs found" }
    Write-Host "Available Virtual Machines:" -ForegroundColor Yellow
    for ($i = 0; $i -lt $vms.Count; $i++) { Write-Host "[$i] $($vms[$i].Name) - State: $($vms[$i].State)" }
    $selection = Read-Host "Select VM number"
    if ($selection -match '^\d+$' -and [int]$selection -lt $vms.Count) { return $vms[[int]$selection] }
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

function Get-FriendlyGPUName {
    param([Parameter(Mandatory)]$Gpu)
    $name = $Gpu.Name
    $instance = if ($Gpu.PSObject.Properties.Name -contains 'InstancePath' -and $Gpu.InstancePath) { $Gpu.InstancePath } else { $name }
    $vendorId = $null; $devId = $null
    if ($instance -match 'VEN_([0-9A-Fa-f]{4})') { $vendorId = $matches[1].ToUpper() }
    if ($instance -match 'DEV_([0-9A-Fa-f]{4})') { $devId = $matches[1].ToUpper() }

    $vendor = Get-GPUVendorFromDevice -Gpu $Gpu
    $pnp = Get-PnpDisplayCache
    $friendly = $vendor
    if (($vendorId -or $devId) -and $pnp.Count -gt 0) {
        $pnpMatches = $pnp | Where-Object {
            ($vendorId -and $_.InstanceId -match "VEN_$vendorId") -and ($devId -and $_.InstanceId -match "DEV_$devId")
        }
        if (-not $pnpMatches -and $vendorId) { $pnpMatches = $pnp | Where-Object { $_.InstanceId -match "VEN_$vendorId" } }
        if ($pnpMatches -and $pnpMatches[0].FriendlyName) { $friendly = "$vendor - $($pnpMatches[0].FriendlyName)" }
        elseif ($vendorId) { $friendly = "$vendor (VEN_$vendorId DEV_$devId)" }
    }
    return $friendly
}

function Select-GPU {
    $gpus = Get-VMHostPartitionableGpu
    if (-not $gpus -or $gpus.Count -eq 0) { throw "No partitionable GPUs found" }
    Write-Host "Available GPUs:" -ForegroundColor Yellow
    for ($i = 0; $i -lt $gpus.Count; $i++) {
        $friendly = Get-FriendlyGPUName -Gpu $gpus[$i]
        Write-Host "[$i] $friendly - $($gpus[$i].Name)" -ForegroundColor White
        Write-Host "    Instance Path: $($gpus[$i].InstancePath)" -ForegroundColor Gray
    }
    $selection = Read-Host "Select GPU number"
    if ($selection -match '^\d+$' -and [int]$selection -lt $gpus.Count) { return $gpus[[int]$selection] }
    throw "Invalid GPU selection"
}

function Confirm-VMStopped {
    param([string]$VMName)
    $vm = Get-VM -Name $VMName
    if ($vm.State -eq 'Running') {
        $resp = Read-Host "VM '$VMName' is running. Stop it now? (Y/N)"
        if ($resp -match '^[Yy]$') {
            Write-Host "Stopping VM $VMName ..." -ForegroundColor Yellow
            Stop-VM -Name $VMName -Force
            Write-Host "VM stopped." -ForegroundColor Green
        } else {
            throw "VM must be stopped"
        }
    }
}

function Enable-GPUPV {
    param([string]$VMName)
    Write-Host "Enabling Guest Service Interface and GPU-PV settings..." -ForegroundColor Yellow
    Enable-VMIntegrationService -VMName $VMName -Name "Guest Service Interface"
    Set-VM -Name $VMName -GuestControlledCacheTypes $true -LowMemoryMappedIoSpace 1GB -HighMemoryMappedIoSpace 32GB
    $existingGPU = Get-VMGpuPartitionAdapter -VMName $VMName -ErrorAction SilentlyContinue
    if ($existingGPU) { Remove-VMGpuPartitionAdapter -VMName $VMName }
    Add-VMGpuPartitionAdapter -VMName $VMName
    Set-VMGpuPartitionAdapter -VMName $VMName -MinPartitionVRAM 80000000 -MaxPartitionVRAM 100000000 -OptimalPartitionVRAM 100000000 -MinPartitionEncode 80000000 -MaxPartitionEncode 100000000 -OptimalPartitionEncode 100000000 -MinPartitionDecode 80000000 -MaxPartitionDecode 100000000 -OptimalPartitionDecode 100000000 -MinPartitionCompute 80000000 -MaxPartitionCompute 100000000 -OptimalPartitionCompute 100000000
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
    $stagingDir = "$env:TEMP\GPUPV_Staging"
    if (Test-Path $stagingDir) { Remove-Item -Path $stagingDir -Recurse -Force }
    New-Item -ItemType Directory -Path $stagingDir | Out-Null
    New-Item -ItemType Directory -Path "$stagingDir\drivers" | Out-Null
    New-Item -ItemType Directory -Path "$stagingDir\lib" | Out-Null
    Write-Host "Copying drivers from $DriverFolder" -ForegroundColor Gray
    Copy-Item -Path "$DriverFolder" -Destination "$stagingDir\drivers" -Recurse -Force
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

function Copy-And-OptionallyRun {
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
    Write-Host "Creating remote staging directory ~/$remoteStaging" -ForegroundColor Gray
    ssh "$GuestUser@$vmIp" "mkdir -p $remoteStaging" | Out-Null
    Write-Host "Uploading drivers..." -ForegroundColor Gray
    scp -r "$StagingDir\drivers" "$GuestUser@$vmIp`:$remoteStaging/"
    Write-Host "Uploading libs..." -ForegroundColor Gray
    scp -r "$StagingDir\lib" "$GuestUser@$vmIp`:$remoteStaging/"
    $script1 = Join-Path $PSScriptRoot "setup-gpupv-guest.sh"
    $script2 = Join-Path $PSScriptRoot "update-gpupv-drivers-guest.sh"
    if (Test-Path $script1) { Write-Host "Uploading setup-gpupv-guest.sh" -ForegroundColor Gray; scp "$script1" "$GuestUser@$vmIp`:$remoteStaging/" }
    if (Test-Path $script2) { Write-Host "Uploading update-gpupv-drivers-guest.sh" -ForegroundColor Gray; scp "$script2" "$GuestUser@$vmIp`:$remoteStaging/" }

    $runRemote = Read-Host "Execute guest setup script now? (Y/N)"
    if ($runRemote -match '^[Yy]$') {
        Write-Host "Running setup-gpupv-guest.sh remotely (sudo)..." -ForegroundColor Yellow
        ssh -t "$GuestUser@$vmIp" "chmod +x ~/$remoteStaging/setup-gpupv-guest.sh && sudo ~/$remoteStaging/setup-gpupv-guest.sh"
        if ($LASTEXITCODE -eq 0) { Write-Host "Guest setup completed; cleaning staging directory" -ForegroundColor Green; try { Remove-Item -Path $StagingDir -Recurse -Force } catch {} }
        else { Write-Host "Guest setup reported an error" -ForegroundColor Red }
    }
}


# Main script
Write-Host "Step 1: Select Virtual Machine" -ForegroundColor Cyan
$selectedVM = Select-VM
Write-Host "Selected VM: $($selectedVM.Name)" -ForegroundColor Green

Write-Host "Step 2: Select GPU" -ForegroundColor Cyan
$selectedGPU = Select-GPU
Write-Host "Selected GPU: $($selectedGPU.Name)" -ForegroundColor Green

Write-Host "Step 3: Configure GPU-PV" -ForegroundColor Cyan
Confirm-VMStopped -VMName $selectedVM.Name
Enable-GPUPV -VMName $selectedVM.Name
Write-Host "GPU-PV configuration complete" -ForegroundColor Green

Write-Host "Step 4: Stage GPU drivers and WSL libs" -ForegroundColor Cyan
$selectedVendor = Get-GPUVendorFromDevice -Gpu $selectedGPU
Write-Host "Selected GPU Vendor: $selectedVendor" -ForegroundColor Gray
$driver = Find-DriverFolder -Vendor $selectedVendor
if (-not $driver) { $driverPath = Read-Host "Enter the full path to your GPU driver folder" } else { $driverPath = $driver.Path; Write-Host "Driver package: $driverPath ($([math]::Round($driver.Size / 1MB, 2)) MB) [Source: $($driver.Source)]" -ForegroundColor Green }
if (-not $driverPath -or -not (Test-Path $driverPath)) { throw "Driver folder not found: $driverPath" }
$stagingDir = Export-DriversAndLibs -DriverFolder $driverPath
Write-Host "Driver files staged at: $stagingDir" -ForegroundColor Yellow

Write-Host "Step 5: Transfer Files and Execute Setup" -ForegroundColor Cyan
$sshUser = Read-Host "Enter SSH Username (leave blank to skip transfer)"
if (-not [string]::IsNullOrWhiteSpace($sshUser)) { Copy-And-OptionallyRun -StagingDir $stagingDir -VMName $selectedVM.Name -GuestUser $sshUser }
Write-Host "Next steps (Manual):" -ForegroundColor Cyan
Write-Host "1. Copy drivers to the VM at ~/gpupv-staging/drivers" -ForegroundColor White
Write-Host "2. Run the guest setup script on the Linux VM" -ForegroundColor White