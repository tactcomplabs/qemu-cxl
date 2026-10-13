# Reinstall kernel modules to incorporate new driver changes
# Assume that the user has already rebuilt the kernel image
# and the changed module is listed as =m

set -e

REPO_ROOT=$(git rev-parse --show-toplevel)

reload-modules() {
    local machine=$1
    sudo qemu-nbd --connect /dev/nbd0 ${REPO_ROOT}/images/${machine}-disk.qcow2
    sudo mount /dev/nbd0p1 /mnt/guest
    sudo make -C ${REPO_ROOT}/kernel modules_install INSTALL_MOD_PATH=/mnt/guest INSTALL_MOD_STRIP=1
    sudo umount /mnt/guest && sudo qemu-nbd --disconnect /dev/nbd0
}

sudo modprobe nbd
reload-modules "host"
reload-modules "device"