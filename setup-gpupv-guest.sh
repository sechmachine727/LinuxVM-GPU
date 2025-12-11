#!/bin/bash

#
# GPU-PV Guest Setup Script (multi-distro)
# Based on (debain)13-build.sh and file-move-nv.txt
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
        
        # Remove partial DKMS module if it exists
        if [ -n "$VERSION" ]; then
             if dkms status | grep -q "dxgkrnl/$VERSION"; then
                echo "Removing partial DKMS module..."
                dkms remove dxgkrnl/$VERSION --all || true
             fi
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
    
    if [ "$DISTRO_FAMILY" = "debian" ]; then
        DEBIAN_MODE=true
    else
        DEBIAN_MODE=false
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
                    # Check if IgnorePkg line exists
                    if grep -q "^IgnorePkg" /etc/pacman.conf; then
                        sed -i '/^IgnorePkg/s/$/ linux-lts linux-lts-headers/' /etc/pacman.conf
                    else
                        # Add under [options]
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
        # Simple check for very new kernels on other distros
        local major=$(echo $kver | cut -d. -f1)
        local minor=$(echo $kver | cut -d. -f2)
        if [ "$major" -ge 6 ] && [ "$minor" -gt 12 ]; then
             echo -e "${RED}Warning: Kernel $kver is newer than 6.12.${NC}"
             echo -e "${YELLOW}The dxgkrnl driver (based on 6.6) may fail to build due to API changes.${NC}"
             echo -e "${YELLOW}If the build fails, please downgrade to a 6.6 LTS kernel.${NC}"
             read -p "Continue anyway? (y/n) " -n 1 -r
             echo
             if [[ ! $REPLY =~ ^[Yy]$ ]]; then
                exit 1
             fi
        fi
    fi
}

install_base_packages() {
    echo -e "${CYAN}Step 1: Installing dependencies for $DISTRO_FAMILY${NC}"
    case "$DISTRO_FAMILY" in
        debian)
            export DEBIAN_FRONTEND=${DEBIAN_FRONTEND:-noninteractive}
            apt-get update
            # Using specific packages from the reference script
            apt-get install -y git dkms curl dwarves linux-source-6.12 linux-headers-amd64 pahole build-essential
            ;;
        rhel)
            dnf install -y git dkms curl kernel-devel-$(uname -r) kernel-headers make gcc elfutils-libelf-devel
            ;;
        arch)
            if [[ "$(uname -r)" =~ "lts" ]]; then
                 echo -e "${GREEN}LTS Kernel detected. Installing LTS headers...${NC}"
                 pacman -S --noconfirm git dkms curl linux-lts-headers base-devel bc flex bison pahole tar
            else
                 pacman -S --noconfirm git dkms curl linux-headers base-devel bc flex bison pahole tar
            fi
            ;;
        suse)
            zypper install -y git dkms curl kernel-default-devel make gcc
            ;;
        *)
            echo -e "${RED}Unsupported distribution family: $DISTRO_FAMILY${NC}"
            exit 1
            ;;
    esac
}



echo -e "${CYAN}========================================"
echo -e "  GPU-PV Guest Setup Script"
echo -e "========================================${NC}"
echo ""

if [ "$EUID" -ne 0 ]; then
    echo -e "${RED}Please run as root (use sudo)${NC}"
    exit 1
fi

# Configuration
BRANCH=linux-msft-wsl-6.6.y
DXBRANCH=main
WORK_DIR="/usr/src/gpu-pv-build"
DISTRO_FAMILY=""
PKG_REFRESH=""
PKG_INSTALL=""

detect_distro
check_kernel_compatibility
if [ "$DISTRO_FAMILY" = "debian" ]; then
    export DEBIAN_FRONTEND=${DEBIAN_FRONTEND:-noninteractive}
fi
install_base_packages

echo -e "${CYAN}Step 2: Setting up kernel source and tools${NC}"
mkdir -p $WORK_DIR

if $DEBIAN_MODE; then
    cd /usr/src/
    if [ -f "linux-source-6.12.tar.xz" ]; then
        echo -e "${YELLOW}Extracting linux-source-6.12...${NC}"
        tar xf linux-source-6.12.tar.xz
    else
        echo -e "${RED}linux-source-6.12.tar.xz not found!${NC}"
        echo -e "${YELLOW}Attempting to find any linux-source tarball...${NC}"
        TARBALL=$(find /usr/src -name "linux-source-*.tar.xz" | head -n 1)
        if [ -n "$TARBALL" ]; then
             echo -e "${YELLOW}Found $TARBALL, extracting...${NC}"
             tar xf "$TARBALL"
        else
            exit 1
        fi
    fi

    echo -e "${YELLOW}Building resolve_btfids...${NC}"
    SRC_DIR=$(find /usr/src -maxdepth 1 -type d -name "linux-source-*" | grep -v ".tar.xz" | head -n 1)
    if [ -z "$SRC_DIR" ]; then SRC_DIR="/usr/src/linux-source-6.12"; fi
    
    cd "$SRC_DIR/tools/bpf/resolve_btfids"
    make
    
    mkdir -p /usr/src/linux-headers-`uname -r`/tools/bpf/resolve_btfids
    ln -sf "$SRC_DIR/tools/bpf/resolve_btfids/resolve_btfids" /usr/src/linux-headers-`uname -r`/tools/bpf/resolve_btfids/resolve_btfids
    
    HEADERS_DIR="/usr/src/linux-headers-$(uname -r)"
else
    HEADERS_DIR="/lib/modules/$(uname -r)/build"
    if [ ! -d "$HEADERS_DIR" ]; then
        HEADERS_DIR="/usr/src/linux-headers-$(uname -r)"
    fi
    if [ ! -d "$HEADERS_DIR" ]; then
        echo -e "${RED}Kernel headers not found for $(uname -r). Please install headers and retry.${NC}"
        exit 1
    fi
fi

cd /tmp
rm -rf libdxg WSL2-Linux-Kernel

echo -e "${CYAN}Step 3: Cloning repositories${NC}"
echo -e "${YELLOW}Cloning libdxg...${NC}"
git clone -b $DXBRANCH --no-checkout --depth=1 https://github.com/microsoft/libdxg.git
cd libdxg
git sparse-checkout set --no-cone /include
git checkout

cd /tmp
echo -e "${YELLOW}Cloning WSL2-Linux-Kernel...${NC}"
git clone -b $BRANCH --no-checkout --depth=1 https://github.com/microsoft/WSL2-Linux-Kernel.git
cd WSL2-Linux-Kernel
git sparse-checkout set --no-cone /drivers/hv/dxgkrnl /include/uapi/misc/d3dkmthk.h /include/linux/hyperv.h /include/linux/eventfd.h
git checkout

echo -e "${CYAN}Step 4: Preparing dxgkrnl source${NC}"

BATCH='test'
RUN=$(git rev-parse --short HEAD)
VERSION="${RUN}${BATCH}"
DXG_SRC="/usr/src/dxgkrnl-$VERSION"

rm -rf "$DXG_SRC"
mkdir -p "$DXG_SRC"

cp -r drivers/hv/dxgkrnl/* "$DXG_SRC/"
mkdir -p "$DXG_SRC/include/uapi/misc"
mkdir -p "$DXG_SRC/include/linux"
mkdir -p "$DXG_SRC/include/libdxg"

cp -r /tmp/libdxg/include/* "$DXG_SRC/include/libdxg/"
cp include/uapi/misc/d3dkmthk.h "$DXG_SRC/include/uapi/misc/d3dkmthk.h"
cp include/linux/hyperv.h "$DXG_SRC/include/linux/hyperv_dxgkrnl.h"
cp include/linux/eventfd.h "$DXG_SRC/include/linux/eventfd.h"

# Patching files
sed -i 's/\$(CONFIG_DXGKRNL)/m/' "$DXG_SRC/Makefile"
sed -i 's#<uapi/linux/eventfd.h>#<linux/eventfd.h>#g' "$DXG_SRC/include/linux/eventfd.h"
sed -i 's#linux/hyperv.h#linux/hyperv_dxgkrnl.h#' "$DXG_SRC/dxgmodule.c"
sed -i 's/l(event->cpu_event, 1)/l(event->cpu_event)/g' "$DXG_SRC/dxgmodule.c"

if $DEBIAN_MODE; then
    echo "EXTRA_CFLAGS=-I\$(PWD)/include -D_MAIN_KERNEL_ -DCONFIG_DXGKRNL=m -include $DXG_SRC/include/extra-defines.h -I $DXG_SRC/include/libdxg/ -I $SRC_DIR/include/linux/ -include $SRC_DIR/include/linux/vmalloc.h -include $DXG_SRC/include/uapi/misc/d3dkmthk.h -Wno-empty-body" >> "$DXG_SRC/Makefile"
else
    echo "EXTRA_CFLAGS=-I\$(PWD)/include -D_MAIN_KERNEL_ -DCONFIG_DXGKRNL=m -include $DXG_SRC/include/extra-defines.h -I $DXG_SRC/include/libdxg/ -I $HEADERS_DIR/include/ -include $DXG_SRC/include/uapi/misc/d3dkmthk.h -Wno-empty-body" >> "$DXG_SRC/Makefile"
fi

# Download extra-defines.h
wget -O "$DXG_SRC/include/extra-defines.h" https://raw.githubusercontent.com/MBRjun/dxgkrnl-dkms-lts/master/extra-defines.h

# Copy vmlinux BTF
if [ -f /sys/kernel/btf/vmlinux ]; then
    if $DEBIAN_MODE; then
        cp /sys/kernel/btf/vmlinux /usr/lib/modules/`uname -r`/build/ || true
    else
        cp /sys/kernel/btf/vmlinux $HEADERS_DIR/ || true
    fi
fi

echo -e "${CYAN}Step 5: Building and Installing via DKMS${NC}"

cat > "$DXG_SRC/dkms.conf" <<EOF
PACKAGE_NAME="dxgkrnl"
PACKAGE_VERSION="$VERSION"
BUILT_MODULE_NAME="dxgkrnl"
DEST_MODULE_LOCATION="/kernel/drivers/hv/dxgkrnl/"
AUTOINSTALL="yes"
EOF

# Clean old DKMS
if dkms status | grep -q "dxgkrnl"; then
    echo -e "${YELLOW}Removing old dxgkrnl DKMS module...${NC}"
    OLD_VER=$(dkms status | grep dxgkrnl | cut -d',' -f2 | tr -d ' ')
    dkms remove dxgkrnl/$OLD_VER --all || true
fi

echo -e "${YELLOW}Adding DKMS module...${NC}"
dkms add dxgkrnl/$VERSION
echo -e "${YELLOW}Building DKMS module...${NC}"
dkms build dxgkrnl/$VERSION
echo -e "${YELLOW}Installing DKMS module...${NC}"
dkms install dxgkrnl/$VERSION

echo -e "${GREEN}DKMS setup complete!${NC}"

echo -e "${CYAN}Step 6: Installing Drivers and Libraries${NC}"

DRIVER_SRC=""
LIB_SRC=""

is_valid_driver_src() {
    local dir=$1
    if find "$dir" -maxdepth 2 -type d \( -name "nv*.inf_amd64_*" -o -name "u*.inf_amd64_*" -o -name "ati*.inf_amd64_*" -o -name "iigd*.inf_amd64_*" \) 2>/dev/null | grep -q .; then
        return 0
    fi
    return 1
}

# Check user home directory first (most likely location for manual copy)
if [ -d "$HOME/gpupv-staging/drivers" ] && is_valid_driver_src "$HOME/gpupv-staging/drivers"; then
    DRIVER_SRC="$HOME/gpupv-staging/drivers"
    LIB_SRC="$HOME/gpupv-staging/lib"
elif [ -d "/home/$SUDO_USER/gpupv-staging/drivers" ] && is_valid_driver_src "/home/$SUDO_USER/gpupv-staging/drivers"; then
    DRIVER_SRC="/home/$SUDO_USER/gpupv-staging/drivers"
    LIB_SRC="/home/$SUDO_USER/gpupv-staging/lib"
# Then check /tmp
elif [ -d "/tmp/drivers" ] && is_valid_driver_src "/tmp/drivers"; then
    DRIVER_SRC="/tmp/drivers"
    LIB_SRC="/tmp/lib"
# Finally check current directory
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
DRIVER_SRC_ABS=$(readlink -f "$DRIVER_SRC")
echo "Source Path: $DRIVER_SRC_ABS"
echo "Source Contents:"
ls -la "$DRIVER_SRC"

if [ -z "$(ls -A "$DRIVER_SRC")" ]; then
   echo -e "${RED}Error: Source driver directory $DRIVER_SRC is empty!${NC}"
   exit 1
fi

echo "Executing: cp -rv \"$DRIVER_SRC\"/* /usr/lib/wsl/drivers/"
cp -rv "$DRIVER_SRC"/* /usr/lib/wsl/drivers/

echo "Destination Contents (/usr/lib/wsl/drivers):"
ls -la /usr/lib/wsl/drivers/

# Copy libs
if [ -d "$LIB_SRC" ]; then
    echo -e "${YELLOW}Copying libraries...${NC}"
    cp -r "$LIB_SRC"/* /usr/lib/wsl/lib/
fi

echo "Searching for driver vendor folders in /usr/lib/wsl/drivers..."
NV_DRIVER_DIR=$(find /usr/lib/wsl/drivers -name "nv*.inf_amd64_*" -type d | head -n 1)
AMD_DRIVER_DIR=$(find /usr/lib/wsl/drivers -name "u*.inf_amd64_*" -o -name "ati*.inf_amd64_*" -type d | head -n 1)
INTEL_DRIVER_DIR=$(find /usr/lib/wsl/drivers -name "iigd*.inf_amd64_*" -type d | head -n 1)
echo "NVIDIA: '$NV_DRIVER_DIR'"; echo "AMD: '$AMD_DRIVER_DIR'"; echo "Intel: '$INTEL_DRIVER_DIR'"

if [ -n "$NV_DRIVER_DIR" ]; then
    echo -e "${YELLOW}Found driver folder: $NV_DRIVER_DIR${NC}"
    echo -e "${YELLOW}Copying .so files from driver package...${NC}"
    cp "$NV_DRIVER_DIR"/*.so* /usr/lib/wsl/lib/
    cp "$NV_DRIVER_DIR"/nvidia-smi /usr/lib/wsl/lib/ || true
elif [ -n "$AMD_DRIVER_DIR" ]; then
    echo -e "${YELLOW}Found AMD driver folder: $AMD_DRIVER_DIR${NC}"
    cp "$AMD_DRIVER_DIR"/*.so* /usr/lib/wsl/lib/ 2>/dev/null || true
elif [ -n "$INTEL_DRIVER_DIR" ]; then
    echo -e "${YELLOW}Found Intel driver folder: $INTEL_DRIVER_DIR${NC}"
    cp "$INTEL_DRIVER_DIR"/*.so* /usr/lib/wsl/lib/ 2>/dev/null || true
else
    echo -e "${RED}Error: No vendor driver folder (nv/u/ati/iigd *.inf_amd64_*) found in /usr/lib/wsl/drivers${NC}"
    echo -e "${YELLOW}Contents of /usr/lib/wsl/drivers:${NC}"
    ls -F /usr/lib/wsl/drivers/

    echo -e "${YELLOW}Checking for flattened structure...${NC}"
    if ls /usr/lib/wsl/drivers/nvwgf2umx.dll >/dev/null 2>&1; then
         echo -e "${RED}Drivers appear to be flattened (no folder structure).${NC}"
         echo -e "${RED}Please re-run the Host setup script to copy the full driver folder.${NC}"
         echo -e "${RED}Or manually move files into a folder named like 'nvlti.inf_amd64_xxxx'${NC}"
    fi
    
    echo -e "${RED}Stopping script due to missing drivers.${NC}"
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

# Configure PATH
echo -e "${YELLOW}Configuring PATH...${NC}"
echo 'export PATH=$PATH:/usr/lib/wsl/lib' | tee /etc/profile.d/wsl.sh > /dev/null
chmod +x /etc/profile.d/wsl.sh

# Load module
echo -e "${YELLOW}Loading dxgkrnl...${NC}"
modprobe dxgkrnl || echo -e "${RED}Failed to load dxgkrnl${NC}"

# Add to modules
if ! grep -q "dxgkrnl" /etc/modules; then
    echo "dxgkrnl" >> /etc/modules
fi

if [ "$DISTRO_FAMILY" = "debian" ]; then
    update-initramfs -u
else
    # Generic fallback for other distros
    dracut --force || update-initramfs -u || echo "Warning: Could not update initramfs"
fi

echo -e "${GREEN}Setup Complete! Please reboot.${NC}"

# Post-success cleanup: remove temporary build clones to save space
echo -e "${YELLOW}Cleaning up temporary build files...${NC}"
rm -rf /tmp/libdxg /tmp/WSL2-Linux-Kernel "$WORK_DIR"
