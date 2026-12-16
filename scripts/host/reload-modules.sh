#!/bin/bash
# Reinstall kernel modules to incorporate new driver changes
# Assume that the user has already rebuilt the kernel image
# and the changed module is listed as =m
#
# Usage: ./reload-modules.sh

set -e

REPO_ROOT=$(git rev-parse --show-toplevel)
source "$(dirname "${BASH_SOURCE[0]}")/arch-env.sh"

kernel_require_built

reload-modules() {
    local disk=$1
    sudo "$QEMU_NBD" --connect /dev/nbd0 "${REPO_ROOT}/images/${disk}"
    sudo mount /dev/nbd0p1 /mnt/guest
    sudo make -C ${KERNEL_SRC} "${KERNEL_MAKE_ARGS[@]}" modules_install INSTALL_MOD_PATH=/mnt/guest INSTALL_MOD_STRIP=1
    sudo umount /mnt/guest && sudo "$QEMU_NBD" --disconnect /dev/nbd0
}

sudo modprobe nbd
reload-modules "$HOST_DISK"
reload-modules "$DEVICE_DISK"
