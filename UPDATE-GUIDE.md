# GPU-PV Driver Update Guide

When you update GPU drivers on Windows, you need to sync them to your Linux VMs. This guide walks through the update process.

Tested on Debian 13 with NVIDIA only. Other setups may vary.

## When to update

**You updated Windows GPU drivers:**  
Run both host and guest update scripts, then reboot the guest.

**You updated the Linux kernel:**  
Just reboot. DKMS should automatically rebuild the dxgkrnl module for the new kernel.

**You updated both:**  
Run both update scripts, then reboot.

## Quick walkthrough

### On Windows host

```powershell
.\Update-GPUPV-Drivers-Host.ps1
```

The script will:
1. Show VMs with GPU-PV enabled (or all VMs if none found)
2. Let you select which VM to update
3. Detect your GPU and find the driver folder
4. Stage drivers and WSL libraries to `%TEMP%\GPUPV_Staging_Update`
5. Ask for SSH username
6. Try to get VM's IP automatically (or ask you for it)
7. Upload drivers, libraries, and the guest update script via SCP
8. Optionally run the guest script remotely via SSH

### On Linux guest

If you didn't use the remote execution option:

```bash
cd ~/gpupv-staging
sudo bash update-gpupv-drivers-guest.sh
```

The script will:
1. Check kernel compatibility (Arch users: warns about non-LTS kernels)
2. Look for drivers in these locations (in order):
   - `~/gpupv-staging/drivers`
   - `/home/$SUDO_USER/gpupv-staging/drivers`
   - `/tmp/drivers`
   - `./drivers`
3. Back up existing drivers to `/usr/lib/wsl/drivers.bak` and `/usr/lib/wsl/lib.bak`
4. Copy new driver files and libraries
5. Detect vendor (NVIDIA/AMD/Intel) and copy .so files from driver folder
6. Set permissions (555, root:root)
7. Create symlinks for CUDA libraries
8. Configure ldconfig
9. Rebuild DKMS module for current kernel only
10. Update initramfs
11. Test if module loads

Reboot when done:
```bash
sudo reboot
```

## What actually happens

### Host script details

**VM selection:**
- Filters for VMs with GPU-PV enabled (checks if `Get-VMGpuPartitionAdapter` returns anything)
- Falls back to showing all VMs if none have GPU-PV
- Shows VM state (Running/Off)

**Driver detection:**
- Checks WMI (`Win32_VideoController.InstalledDisplayDrivers`) first
- Scans `C:\Windows\System32\DriverStore\FileRepository` for driver .inf files
- Vendor-specific patterns:
  - NVIDIA: `nv*.inf`
  - AMD: `u*.inf`, `ati*.inf`
  - Intel: `iigd*.inf`
- Picks largest driver folder by size

**File staging:**
- Creates temp folder: `%TEMP%\GPUPV_Staging_Update`
- Copies driver folder **contents** (not the folder itself) to `drivers/`
- Copies WSL libraries from:
  - `C:\Windows\System32\lxss\lib`
  - `C:\Program Files\WSL\lib` (if exists)

**Transfer:**
- Starts VM if not running
- Tries to get IP from `Get-VMNetworkAdapter` (retries up to 10 times)
- Uses SCP with `-o StrictHostKeyChecking=no` (skips host key verification)
- Creates `~/gpupv-staging` on guest
- Uploads `drivers/`, `lib/`, and `update-gpupv-drivers-guest.sh`
- Optionally runs the script via SSH with `-t` (pseudo-terminal for sudo)

### Guest script details

**Driver location search:**
Checks these paths in order:
1. `$HOME/gpupv-staging/drivers`
2. `/home/$SUDO_USER/gpupv-staging/drivers`
3. `/tmp/drivers`
4. `./drivers`

Must contain vendor driver folder matching: `nv*.inf_amd64_*`, `u*.inf_amd64_*`, `ati*.inf_amd64_*`, or `iigd*.inf_amd64_*`

**Backup strategy:**
- Single backup: `drivers.bak` and `lib.bak`
- Overwrites previous backup on each run
- Auto-restores on failure (trap on INT/TERM)

**Vendor detection:**
Searches `/usr/lib/wsl/drivers/` for:
- NVIDIA: `nv*.inf_amd64_*`
- AMD: `u*.inf_amd64_*` or `ati*.inf_amd64_*`
- Intel: `iigd*.inf_amd64_*`

Copies `.so*` files from vendor folder to `/usr/lib/wsl/lib/`

**DKMS rebuild logic:**
- Only rebuilds for current kernel: `dkms build -m dxgkrnl -v $VERSION -k $(uname -r)`
- Unloads module first if loaded: `modprobe -r dxgkrnl` or `rmmod dxgkrnl`
- Checks if already built for this kernel (rebuilds anyway to apply driver updates)
- On failure, shows build log location: `/var/lib/dkms/dxgkrnl/$VERSION/build/make.log`
- Skips rebuild if no DKMS module found at all

**Initramfs updates:**
- Debian/Ubuntu: `update-initramfs -u`
- RHEL/CentOS/Fedora/Rocky/Alma: `dracut --force`
- SUSE/openSUSE: `dracut --force`
- Arch: `mkinitcpio -P`

**Kernel compatibility checks:**
- Arch Linux: Warns if not on LTS kernel, offers to install `linux-lts` and lock it
- RHEL/SUSE: Warns if kernel > 6.12
- The dxgkrnl module is built from WSL2 kernel source which targets kernel 6.6.x

## Error handling

**On guest script failure:**
- Automatically restores from `.bak` if it exists
- Cleanup happens on INT or TERM signals

**If DKMS build fails:**
Check the build log:
```bash
sudo cat /var/lib/dkms/dxgkrnl/<version>/build/make.log
```

Common causes:
- Kernel too new (>6.12) - use LTS kernel on Arch
- Missing kernel headers
- Missing build dependencies

**If module won't load after rebuild:**
```bash
sudo dmesg | grep dxgkrnl
```

Could be normal if kernel was updated - module loads on next boot.

**If host can't find drivers:**
Manually locate:
```powershell
Get-ChildItem -Path "C:\Windows\System32\DriverStore\FileRepository" -Filter "*.inf" -Recurse | Where-Object { $_.Name -like "nv*" -or $_.Name -like "u*" -or $_.Name -like "iigd*" }
```

## Verification

After reboot:

```bash
# Module loaded?
lsmod | grep dxgkrnl

# GPU detected?
lspci | grep -i vga

# DRM devices?
ls -la /dev/dri/

# NVIDIA specific
nvidia-smi
```

## File locations

**Windows host:**
- Staging: `%TEMP%\GPUPV_Staging_Update\`
- Drivers: `C:\Windows\System32\DriverStore\FileRepository\nv*.inf_amd64_*\` (or similar)
- WSL libs: `C:\Windows\System32\lxss\lib\`

**Linux guest:**
- Drivers: `/usr/lib/wsl/drivers/`
- Libraries: `/usr/lib/wsl/lib/`
- Backup: `/usr/lib/wsl/drivers.bak`, `/usr/lib/wsl/lib.bak`
- DKMS source: `/usr/src/dxgkrnl-<version>/`
- DKMS builds: `/var/lib/dkms/dxgkrnl/<version>/`
- Build logs: `/var/lib/dkms/dxgkrnl/<version>/build/make.log`
- Ldconfig: `/etc/ld.so.conf.d/ld.wsl.conf`

## Manual DKMS operations

If automatic rebuild fails:

```bash
# Check status
dkms status

# Build for current kernel
sudo dkms build -m dxgkrnl -v <version> -k $(uname -r)

# Install for current kernel
sudo dkms install -m dxgkrnl -v <version> -k $(uname -r)

# Rebuild for all installed kernels
sudo dkms autoinstall

# Force rebuild
sudo dkms remove -m dxgkrnl -v <version> --all
sudo dkms build -m dxgkrnl -v <version> -k $(uname -r)
sudo dkms install -m dxgkrnl -v <version> -k $(uname -r)
```

## Manual rollback

If the automatic rollback didn't work:

```bash
# Restore from backup
sudo rm -rf /usr/lib/wsl/drivers
sudo rm -rf /usr/lib/wsl/lib
sudo mv /usr/lib/wsl/drivers.bak /usr/lib/wsl/drivers
sudo mv /usr/lib/wsl/lib.bak /usr/lib/wsl/lib

# Reconfigure
sudo ldconfig

# Reboot
sudo reboot
```

## Differences from setup script

The update script **does not**:
- Install dependencies
- Clone WSL kernel source
- Build dxgkrnl from source
- Add DKMS configuration
- It only rebuilds existing DKMS module

If DKMS module doesn't exist, you need to run `setup-gpupv-guest.sh` first.

## Scheduling

To check for driver updates automatically:

```powershell
.\Schedule-GPUPV-DriverCheck.ps1
```

Creates a scheduled task running daily at 2 AM.

Or manually:
```powershell
$Action = New-ScheduledTaskAction -Execute "PowerShell.exe" -Argument "-File C:\Path\To\Update-GPUPV-Drivers-Host.ps1"
$Trigger = New-ScheduledTaskTrigger -Daily -At 2am
Register-ScheduledTask -TaskName "GPUPV-DriverUpdate" -Action $Action -Trigger $Trigger -RunLevel Highest
```

## Known issues

**Arch Linux kernel > 6.12:**
The dxgkrnl module may fail to build due to kernel API changes. Use `linux-lts` package.

**Module loads but nvidia-smi not found:**
The scripts install drivers and wsl libraries, which should have nvidia-smi. If it's not found, look in `/usr/lib/wsl/lib/` and subdirectories for nvidia-smi. If not present, just remove dkms module and reinstall drivers from scratch. May or may not help.

**SCP connection refused:**
Make sure SSH server is running on guest:
```bash
sudo systemctl start sshd
sudo systemctl enable sshd
```

**Permission denied copying files:**
Make sure you're using sudo on the guest script.

## See also

- [AUTOMATED-SETUP-GUIDE.md](AUTOMATED-SETUP-GUIDE.md) - Initial setup process
- [README.md](README.md) - Overview and quick start
