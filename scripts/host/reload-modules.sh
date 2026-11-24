# Reinstall kernel modules to incorporate new driver changes
# Assume that the user has already rebuilt the kernel image
# and the changed module is listed as =m
#
# Usage: ./reload-modules.sh [--x86|--riscv]
#   Uses kernel/build/{x86,rv64} if kernel/build exists, otherwise builds in-tree.

set -e

REPO_ROOT=$(git rev-parse --show-toplevel)
source "$(dirname "${BASH_SOURCE[0]}")/kernel-env.sh"

ARCH="x86"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --x86)
            ARCH="x86"
            shift
            ;;
        --riscv)
            ARCH="riscv"
            shift
            ;;
        *)
            echo "Unknown option: $1"
            exit 1
            ;;
    esac
done

kernel_select_arch ${ARCH}
kernel_require_built

# x86 disks keep their original names; other arches are suffixed
DISK_SUFFIX=""
if [[ $ARCH != "x86" ]]; then
    DISK_SUFFIX="-${ARCH}"
fi

reload-modules() {
    local machine=$1
    sudo qemu-nbd --connect /dev/nbd0 ${REPO_ROOT}/images/${machine}-disk${DISK_SUFFIX}.qcow2
    sudo mount /dev/nbd0p1 /mnt/guest
    sudo make -C ${KERNEL_SRC} "${KERNEL_MAKE_ARGS[@]}" modules_install INSTALL_MOD_PATH=/mnt/guest INSTALL_MOD_STRIP=1
    sudo umount /mnt/guest && sudo qemu-nbd --disconnect /dev/nbd0
}

sudo modprobe nbd
reload-modules "host"
reload-modules "device"
