#!/bin/bash

#
# GPU-PV Driver Update Script for Linux Guest
# Re-written to match logic from setup-gpupv-guest.sh
#

set -e
set -o pipefail

# Color codes
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

# Cleanup function
cleanup() {
    local exit_code=$?
    if [ $exit_code -ne 0 ]; then
        echo -e "${RED}Script failed with exit code $exit_code${NC}"
        echo -e "${YELLOW}Performing cleanup...${NC}"
        
        # Restore backups if they exist
        if [ -d "/usr/lib/wsl/drivers.bak" ]; then
            echo "Restoring drivers backup..."
            rm -rf /usr/lib/wsl/drivers
            mv /usr/lib/wsl/drivers.bak /usr/lib/wsl/drivers
        fi
        if [ -d "/usr/lib/wsl/lib.bak" ]; then
            echo "Restoring lib backup..."
            rm -rf /usr/lib/wsl/lib
            mv /usr/lib/wsl/lib.bak /usr/lib/wsl/lib
        fi
        
        echo -e "${RED}Cleanup complete. System reverted to previous state (where possible).${NC}"
    fi
    exit $exit_code
}

trap cleanup INT TERM

detect_distro() {
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        case "$ID" in
            ubuntu|debian|kali) DISTRO_FAMILY="debian" ;;
            rhel|centos|fedora|rocky|almalinux) DISTRO_FAMILY="rhel" ;;
            opensuse*|sles|suse) DISTRO_FAMILY="suse" ;;
            arch|manjaro) DISTRO_FAMILY="arch" ;;
            *)
                case "$ID_LIKE" in
                    *debian*) DISTRO_FAMILY="debian" ;;
                    *rhel*|*fedora*) DISTRO_FAMILY="rhel" ;;
                    *suse*) DISTRO_FAMILY="suse" ;;
                    *arch*) DISTRO_FAMILY="arch" ;;
                    *) DISTRO_FAMILY="unknown" ;;
                esac
            ;;
        esac
    else
        DISTRO_FAMILY="unknown"
    fi
}

check_kernel_compatibility() {
    local kver=$(uname -r)
    
    echo -e "${CYAN}Checking kernel compatibility... Current: $kver${NC}"
    
    if [ "$DISTRO_FAMILY" = "arch" ]; then
        if [[ ! "$kver" =~ "lts" ]]; then
            echo -e "${YELLOW}Arch Linux detected on non-LTS kernel.${NC}"
            echo -e "${YELLOW}Newer kernels (>6.12) may break the dxgkrnl build due to API changes.${NC}"
            echo -e "${YELLOW}It is HIGHLY RECOMMENDED to switch to the LTS kernel (6.6.x) for stability.${NC}"
            
            read -p "Install linux-lts, lock it, and reboot? (y/n) " -n 1 -r
            echo
            if [[ $REPLY =~ ^[Yy]$ ]]; then
                echo -e "${YELLOW}Installing linux-lts...${NC}"
                pacman -Sy --noconfirm linux-lts linux-lts-headers
                
                # Lock kernel updates
                if ! grep -q "IgnorePkg.*linux-lts" /etc/pacman.conf; then
                    echo -e "${YELLOW}Locking linux-lts in pacman.conf...${NC}"
                    if grep -q "^IgnorePkg" /etc/pacman.conf; then
                        sed -i '/^IgnorePkg/s/$/ linux-lts linux-lts-headers/' /etc/pacman.conf
                    else
                        sed -i '/\[options\]/a IgnorePkg = linux-lts linux-lts-headers' /etc/pacman.conf
                    fi
                fi

                # Update bootloader (GRUB)
                if [ -f /boot/grub/grub.cfg ]; then
                    echo -e "${YELLOW}Updating GRUB...${NC}"
                    if command -v grub-mkconfig >/dev/null; then
                        grub-mkconfig -o /boot/grub/grub.cfg
                    else
                        echo -e "${RED}grub-mkconfig not found. Please update your bootloader manually.${NC}"
                    fi
                elif command -v bootctl >/dev/null; then
                     echo -e "${YELLOW}Systemd-boot detected. Please ensure LTS kernel is selected at boot.${NC}"
                fi
                
                echo -e "${GREEN}LTS Kernel installed. Please reboot and select 'Linux LTS' in your bootloader.${NC}"
                echo -e "${YELLOW}After reboot, run this script again.${NC}"
                exit 0
            fi
        fi
    elif [ "$DISTRO_FAMILY" = "rhel" ] || [ "$DISTRO_FAMILY" = "suse" ]; then
        local major=$(echo $kver | cut -d. -f1)
        local minor=$(echo $kver | cut -d. -f2)
        if [ "$major" -ge 6 ] && [ "$minor" -gt 12 ]; then
             echo -e "${RED}Warning: Kernel $kver is newer than 6.12.${NC}"
             echo -e "${YELLOW}The dxgkrnl driver may fail to build.${NC}"
             read -p "Continue anyway? (y/n) " -n 1 -r
             echo
             if [[ ! $REPLY =~ ^[Yy]$ ]]; then
                exit 1
             fi
        fi
    fi
}

is_valid_driver_src() {
    local dir=$1
    if find "$dir" -maxdepth 2 -type d \( -name "nv*.inf_amd64_*" -o -name "u*.inf_amd64_*" -o -name "ati*.inf_amd64_*" -o -name "iigd*.inf_amd64_*" \) 2>/dev/null | grep -q .; then
        return 0
    fi
    return 1
}

echo -e "${CYAN}========================================"
echo -e "  GPU-PV Driver Update Script (Guest)"
echo -e "========================================${NC}"
echo ""

if [ "$EUID" -ne 0 ]; then
    echo -e "${RED}Please run as root (use sudo)${NC}"
    exit 1
fi

detect_distro
check_kernel_compatibility

# Locate Drivers
DRIVER_SRC=""
LIB_SRC=""

# Check user home directory first
if [ -d "$HOME/gpupv-staging/drivers" ] && is_valid_driver_src "$HOME/gpupv-staging/drivers"; then
    DRIVER_SRC="$HOME/gpupv-staging/drivers"
    LIB_SRC="$HOME/gpupv-staging/lib"
elif [ -d "/home/$SUDO_USER/gpupv-staging/drivers" ] && is_valid_driver_src "/home/$SUDO_USER/gpupv-staging/drivers"; then
    DRIVER_SRC="/home/$SUDO_USER/gpupv-staging/drivers"
    LIB_SRC="/home/$SUDO_USER/gpupv-staging/lib"
elif [ -d "/tmp/drivers" ] && is_valid_driver_src "/tmp/drivers"; then
    DRIVER_SRC="/tmp/drivers"
    LIB_SRC="/tmp/lib"
elif [ -d "./drivers" ] && is_valid_driver_src "./drivers"; then
    DRIVER_SRC="./drivers"
    LIB_SRC="./lib"
fi

if [ -z "$DRIVER_SRC" ]; then
    echo -e "${RED}Drivers not found! Please copy drivers to ./drivers, /tmp/drivers, or ~/gpupv-staging/drivers${NC}"
    exit 1
fi

echo -e "${GREEN}Found drivers at: $DRIVER_SRC${NC}"

# Backup existing directories
echo -e "${YELLOW}Backing up existing drivers/libs...${NC}"
if [ -d "/usr/lib/wsl/drivers" ]; then
    rm -rf /usr/lib/wsl/drivers.bak
    cp -r /usr/lib/wsl/drivers /usr/lib/wsl/drivers.bak
fi
if [ -d "/usr/lib/wsl/lib" ]; then
    rm -rf /usr/lib/wsl/lib.bak
    cp -r /usr/lib/wsl/lib /usr/lib/wsl/lib.bak
fi

# Prepare directories
mkdir -p /usr/lib/wsl/drivers
mkdir -p /usr/lib/wsl/lib

# Copy drivers
echo -e "${YELLOW}Copying drivers...${NC}"
cp -rv "$DRIVER_SRC"/* /usr/lib/wsl/drivers/

# Copy libs
if [ -d "$LIB_SRC" ]; then
    echo -e "${YELLOW}Copying libraries...${NC}"
    cp -r "$LIB_SRC"/* /usr/lib/wsl/lib/
fi

# Handle Vendor Specifics
echo "Searching for driver vendor folders in /usr/lib/wsl/drivers..."
NV_DRIVER_DIR=$(find /usr/lib/wsl/drivers -name "nv*.inf_amd64_*" -type d | head -n 1)
AMD_DRIVER_DIR=$(find /usr/lib/wsl/drivers -name "u*.inf_amd64_*" -o -name "ati*.inf_amd64_*" -type d | head -n 1)
INTEL_DRIVER_DIR=$(find /usr/lib/wsl/drivers -name "iigd*.inf_amd64_*" -type d | head -n 1)

if [ -n "$NV_DRIVER_DIR" ]; then
    echo -e "${YELLOW}Found NVIDIA driver folder: $NV_DRIVER_DIR${NC}"
    cp "$NV_DRIVER_DIR"/*.so* /usr/lib/wsl/lib/
    cp "$NV_DRIVER_DIR"/nvidia-smi /usr/lib/wsl/lib/ || true
elif [ -n "$AMD_DRIVER_DIR" ]; then
    echo -e "${YELLOW}Found AMD driver folder: $AMD_DRIVER_DIR${NC}"
    cp "$AMD_DRIVER_DIR"/*.so* /usr/lib/wsl/lib/ 2>/dev/null || true
elif [ -n "$INTEL_DRIVER_DIR" ]; then
    echo -e "${YELLOW}Found Intel driver folder: $INTEL_DRIVER_DIR${NC}"
    cp "$INTEL_DRIVER_DIR"/*.so* /usr/lib/wsl/lib/ 2>/dev/null || true
else
    echo -e "${RED}Error: No vendor driver folder found in /usr/lib/wsl/drivers${NC}"
    exit 1
fi

# Set permissions
echo -e "${YELLOW}Setting permissions...${NC}"
chmod -R 555 /usr/lib/wsl
chown -R root:root /usr/lib/wsl

# Symlinks
echo -e "${YELLOW}Creating symlinks...${NC}"
ln -sf /usr/lib/wsl/lib/libd3d12core.so /usr/lib/wsl/lib/libD3D12Core.so
ln -sf /usr/lib/wsl/lib/libcuda.so.1.1 /usr/lib/wsl/lib/libcuda.so.1
ln -sf /usr/lib/wsl/lib/libcuda.so.1 /usr/lib/wsl/lib/libcuda.so
ln -sf /usr/lib/wsl/lib/libnvoptix_loader.so.1 /usr/lib/wsl/lib/libnvoptix.so.1

# Handle libnvidia-ml.so.1
if [ -f "/usr/lib/wsl/lib/libnvidia-ml.so.1" ]; then
    mv /usr/lib/wsl/lib/libnvidia-ml.so.1 /usr/lib/wsl/lib/libnvidia-ml.so.1.1
    ln -sf /usr/lib/wsl/lib/libnvidia-ml.so.1.1 /usr/lib/wsl/lib/libnvidia-ml.so.1
    ln -sf /usr/lib/wsl/lib/libnvidia-ml.so.1 /usr/lib/wsl/lib/libnvidia-ml.so
fi

# Configure ldconfig
echo -e "${YELLOW}Configuring ldconfig...${NC}"
echo '/usr/lib/wsl/lib' | tee /etc/ld.so.conf.d/ld.wsl.conf > /dev/null
ldconfig

# Rebuild DKMS Module
echo -e "${CYAN}Rebuilding DKMS module...${NC}"
CURRENT_KERNEL=$(uname -r)
if dkms status | grep -q "dxgkrnl"; then
    # Get version from dkms status
    DKMS_INFO=$(dkms status | grep "dxgkrnl" | head -n 1)
    VERSION=$(echo "$DKMS_INFO" | cut -d',' -f1 | cut -d'/' -f2 | tr -d ' ')
    
    echo -e "${YELLOW}Found dxgkrnl version: $VERSION${NC}"
    echo -e "${YELLOW}Current kernel: $CURRENT_KERNEL${NC}"
    
    # Check if module is built for current kernel
    if dkms status -m dxgkrnl -v "$VERSION" -k "$CURRENT_KERNEL" | grep -q "installed"; then
        echo -e "${GREEN}Module already built for current kernel. Rebuilding to apply driver updates...${NC}"
    else
        echo -e "${YELLOW}Module not built for kernel $CURRENT_KERNEL. Building now...${NC}"
    fi
    
    # Unload module if currently loaded
    if lsmod | grep -q "^dxgkrnl"; then
        echo -e "${YELLOW}Unloading dxgkrnl module...${NC}"
        modprobe -r dxgkrnl 2>/dev/null || rmmod dxgkrnl 2>/dev/null || true
    fi
    
# Update initramfs
echo -e "${CYAN}Updating initramfs...${NC}"
if [ "$DISTRO_FAMILY" = "debian" ]; then
    update-initramfs -u
elif [ "$DISTRO_FAMILY" = "rhel" ] || [ "$DISTRO_FAMILY" = "suse" ]; then
    dracut --force
elif [ "$DISTRO_FAMILY" = "arch" ]; then
    mkinitcpio -P
else
    update-initramfs -u || dracut --force || echo "Warning: Could not update initramfs"
fi

# Test module loading (optional verification)
echo -e "${CYAN}Verifying module...${NC}"
if modprobe dxgkrnl 2>/dev/null; then
    echo -e "${GREEN}✓ dxgkrnl module loaded successfully${NC}"
    lsmod | grep dxgkrnl
else
    echo -e "${YELLOW}⚠ Module did not load immediately (may require reboot)${NC}"
    echo -e "${YELLOW}This is normal if the kernel was updated. The module will load on next boot.${NC}"
fi

echo -e ""
echo -e "${GREEN}========================================${NC}"
echo -e "${GREEN}Update Complete!${NC}"
echo -e "${GREEN}========================================${NC}"
echo -e ""
echo -e "${CYAN}Next Steps:${NC}"
echo -e "  1. ${YELLOW}Reboot the VM${NC} to ensure all changes take effect"
echo -e "  2. After reboot, verify with: ${YELLOW}lsmod | grep dxgkrnl${NC}"
echo -e "  3. Check GPU detection: ${YELLOW}lspci | grep -i vga${NC}"
echo -e ""s/dxgkrnl/$VERSION/build/make.log for details.${NC}"
        exit 1
    fi
    
    # Install for current kernel
    echo -e "${YELLOW}Installing dxgkrnl/$VERSION for kernel $CURRENT_KERNEL...${NC}"
    if ! dkms install -m dxgkrnl -v "$VERSION" -k "$CURRENT_KERNEL"; then
        echo -e "${RED}DKMS install failed!${NC}"
        exit 1
    fi
    
    echo -e "${GREEN}✓ DKMS module rebuilt successfully for kernel $CURRENT_KERNEL${NC}"
else
    echo -e "${YELLOW}No existing DKMS module found. Skipping rebuild.${NC}"
    echo -e "${YELLOW}If this is a fresh install, please run setup-gpupv-guest.sh instead.${NC}"
fi

# Update initramfs
echo -e "${YELLOW}Updating initramfs...${NC}"
if [ "$DISTRO_FAMILY" = "debian" ]; then
    update-initramfs -u
else
    dracut --force || update-initramfs -u || echo "Warning: Could not update initramfs"
fi

echo -e "${GREEN}Update Complete! Please reboot.${NC}"
