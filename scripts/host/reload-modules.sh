# Reinstall kernel modules to incorporate new driver changes
# Assume that the user has already rebuilt the kernel image
# and the changed module is listed as =m
#
# Usage: ./reload-modules.sh
#   Uses kernel/build/rv64 if kernel/build exists, otherwise builds in-tree.

set -e

REPO_ROOT=$(git rev-parse --show-toplevel)
source "$(dirname "${BASH_SOURCE[0]}")/kernel-env.sh"

kernel_select_arch riscv
kernel_require_built

DISK_SUFFIX="-riscv"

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
