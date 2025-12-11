# Automated GPU-PV Setup Guide

So you want to get GPU passthrough working on your Hyper-V Linux VM. These scripts should make it less painful.

Note: I only tested this on Debian 13 with NVIDIA cards. Other distros might work, might not. This setup is for CUDA compute and NVENC/NVDEC encoding - it won't give you graphics acceleration or let you run games in the VM.

## What you need

- Windows 11 or Windows Server with Hyper-V
- GPU that supports GPU Partitioning (check with `Get-VMHostPartitionableGpu`)
- Linux VM - tested on Debian 13, should work on Ubuntu
- Admin rights on Windows
## Host Setup (Windows side)

### Run the host script

Fire up PowerShell as admin:

```powershell
.\Setup-GPUPV-Host.ps1
```

Script will prompt you to pick your VM and GPU. It'll stop the VM if it's running (it'll ask first), then configure everything.


## The notes below are just for reference - the script does all this for you.

### Transfer the drivers

Drivers get staged at `C:\Users\<YourUser>\AppData\Local\Temp\GPUPV_Staging\drivers`

Get them over to your Linux VM somehow. A few options:

**Using SCP:**
```powershell
scp -r C:\Users\<YourUser>\AppData\Local\Temp\GPUPV_Staging\drivers user@vm-ip:/tmp/
```

**Or let the script do it for you:**
If your VM has SSH enabled and you provide credentials, the script can copy the files for you

### Guest Setup (Linux)

#### 1. Copy the Script to Your VM

Transfer `setup-gpupv-guest. sh` to your Linux VM.

#### 2. Make It Executable

```bash
chmod +x setup-gpupv-guest.sh
```

#### 3. Run the Script
### Guest Setup (Linux side)

#### Get the script on your VM

Copy `setup-gpupv-guest.sh` to your Linux VM however you want.

```bash
chmod +x setup-gpupv-guest.sh
sudo ./setup-gpupv-guest.sh
```

## What the guest script does

The script will handle:
- Installing dependencies (build tools, kernel headers, etc)
- Cloning the WSL kernel source
- Building the dxgkrnl module
- Setting up DKMS so it rebuilds on kernel updates
- Installing the GPU drivers from the Windows host
- Configuring everything

It takes a while, especially the kernel build part.

When it's done, reboot:
```bash
sudo reboot
```

After reboot, check if it worked:

```bash
# Should show your GPU
lspci | grep -i vga

# Module should be loaded
lsmod | grep dxgkrnl

# NVIDIA users only; nvidia-smi should show up
nvidia-smi

## Troubleshooting

### Module won't load
```bash
sudo dmesg | grep dxgkrnl
sudo modprobe -v dxgkrnl
```

### Drivers not found
Check they got copied:
```bash
ls -la /usr/lib/wsl/drivers/
ls -la /usr/lib/wsl/lib/
```

### After kernel update
DKMS should rebuild automatically on boot. If it doesn't:
```bash
sudo dkms autoinstall
sudo reboot
```

## Random notes

- The script has workarounds for Debian [resolve_btfids]((https://github.com/Nislaco/Linux-GPU-V-Scripts-for-Hyper-V/blob/main/resolve_btfids.txt)) issues. I just included them, never tested if it's needed or not. 
- DKMS handles kernel updates automatically (usually)
- Make sure the Windows host has the latest GPU drivers
- Arch Linux: if your kernel is newer than 6.12, use the LTS kernel instead
- This doesn't work for graphics/gaming - just compute and encoding, haven't researched graphics acceleration yet.
- AMD/Intel cards are untested but the detection logic is there

## If things break

Open an issue or check dmesg. The usual Linux debugging applies.