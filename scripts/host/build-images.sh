#!/bin/bash

# Download the Ubuntu image and create the two guest disks and cloud-init configs
# in images/. Overwrites existing guest disks. Run prepare-host.sh first.
#
# Usage: ./build-images.sh

set -euo pipefail

resize_img_and_download_modules() {
    local DISK_IMG=$1
	local OS_IMG=$2
	local OS_IMG_FORMAT=$3
    local MNT_POINT=$4

	# Create disk image, backed by original Ubuntu image
	echo "Creating ${DISK_IMG} with max size 20GB"
	"$QEMU_IMG" create -f qcow2 -b ${OS_IMG} -F ${OS_IMG_FORMAT} ${DISK_IMG} 20G

	# Mount disk to expand main partition past 2GB
	sudo modprobe nbd
	sudo "$QEMU_NBD" --connect /dev/nbd0 ${DISK_IMG}
	sudo growpart /dev/nbd0 1
	sudo e2fsck -f /dev/nbd0p1
	sudo resize2fs /dev/nbd0p1

	# Install kernel modules to guest
	echo "Installing kernel modules to guest"
    sudo mkdir -p ${MNT_POINT}
	sudo mount /dev/nbd0p1 ${MNT_POINT}
	sudo make -C ${KERNEL_SRC} "${KERNEL_MAKE_ARGS[@]}" modules_install INSTALL_MOD_PATH=${MNT_POINT}

	# Unmount and disconnect device
	echo "Unmounting and disconnecting block device"
	sudo umount /mnt/guest	
	sudo "$QEMU_NBD" --disconnect /dev/nbd0
}

download_ubuntu_img() {
  local OS_IMG=$1
  local DOWNLOAD_URL=$2
  if [[ ! -f $OS_IMG ]]; then
	echo "Downloading Ubuntu image from web"
	wget ${DOWNLOAD_URL}
  else 
	echo "Reusing Ubuntu image"
  fi
}

create_cloud_configs() {
	local HOST_NAME=$1
	local USER_NAME=$2
    local OUTPUT_FILE=$3

    cat << EOF > user-data
    #cloud-config
    users:
    -   name: ${USER_NAME}
        sudo: ALL=(ALL) NOPASSWD:ALL
        shell: /bin/bash
        lock_passwd: false

    password: password
    chpasswd:
        list: |
            ${USER_NAME}:password
        expire: false

    hostname: ${HOST_NAME}
    ssh_pwauth: true
EOF

    cat << EOF > meta-data
    instance-id: ${HOST_NAME}
    local-hostname: ${HOST_NAME}
EOF

    cloud-localds ${OUTPUT_FILE} user-data meta-data
    echo "Created cloud config file ${OUTPUT_FILE}"
}

check_prerequisites() {
	if ! command -v cloud-localds &> /dev/null; then
		echo "Missing cloud-localds package: install with sudo apt install cloud-image-utils" >&2
		exit 1
	fi

	if [[ ! -x $QEMU_IMG || ! -x $QEMU_NBD ]]; then
		echo "Missing qemu-img or qemu-nbd in $QEMU_BUILD_DIR; run scripts/host/prepare-host.sh" >&2
		exit 1
	fi
}

REPO_ROOT=$(git rev-parse --show-toplevel)
IMAGE_DIR=${REPO_ROOT}/images
source "$(dirname "${BASH_SOURCE[0]}")/arch-env.sh"

kernel_require_built
check_prerequisites
mkdir -p ${IMAGE_DIR}
cd ${IMAGE_DIR}

download_ubuntu_img ${OS_IMG} ${OS_IMG_URL}

resize_img_and_download_modules ${DEVICE_DISK} ${OS_IMG} ${OS_IMG_FORMAT} "/mnt/guest"
resize_img_and_download_modules ${HOST_DISK} ${OS_IMG} ${OS_IMG_FORMAT} "/mnt/guest"
create_cloud_configs "cxl-host" ${USER} "host-cidata.iso"
create_cloud_configs "cxl-device" ${USER} "device-cidata.iso"
