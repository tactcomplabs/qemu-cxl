#!/bin/bash

set -eou pipefail

resize_img_and_download_modules() {
    local DISK_IMG=$1
	local OS_IMG=$2
	local KERNEL_DIR=$3

	# Create disk image, backed by original Ubuntu image
	echo "Creating ${DISK_IMG} with max size 20GB"
	qemu-img create -f qcow2 -b ${OS_IMG} -F qcow2 ${DISK_IMG} 20G

	# Mount disk to expand main partition past 2GB
	sudo modprobe nbd
	sudo qemu-nbd --connect /dev/nbd0 ${DISK_IMG}
	sudo growpart /dev/nbd0 1
	sudo e2fsck -f /dev/nbd0p1
	sudo resize2fs /dev/nbd0p1

	# Install kernel modules to guest
	echo "Installing kernel modules to guest"
	sudo mount /dev/nbd0p1 /mnt/guest
    cd $KERNEL_DIR
	sudo make modules_install INSTALL_MOD_PATH=/mnt/guest
	cd - > /dev/null

	# Unmount and disconnect device
	echo "Unmounting and disconnecting block device"
	sudo umount /mnt/guest	
	sudo qemu-nbd --disconnect /dev/nbd0
}

download_ubuntu_img() {
  local OS_IMG=$1
  if [[ ! -f $OS_IMG ]]; then
	echo "Downloading Ubuntu image from web"
	wget https://cloud-images.ubuntu.com/releases/24.04/release/${OS_IMG}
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
		echo "Missing cloud-localds package: install with sudo apt install cloud-localds"
		exit
	fi

	if ! command -v qemu-img &> /dev/null; then
		echo "Missing qemu-img, is QEMU built and on your \$PATH?"
		exit
	fi
}


REPO_ROOT=$(git rev-parse --show-toplevel)
KERNEL_DIR=${REPO_ROOT}/kernel
IMAGE_DIR=${REPO_ROOT}/images
OS_IMG="ubuntu-24.04-server-cloudimg-amd64.img"

cd ${IMAGE_DIR}
check_prerequisites
download_ubuntu_img ${OS_IMG}
resize_img_and_download_modules "device-disk.qcow2" ${OS_IMG} ${KERNEL_DIR}
resize_img_and_download_modules "host-disk.qcow2" ${OS_IMG} ${KERNEL_DIR}
create_cloud_configs "cxl-host" ${USER} "host-cidata.iso"
create_cloud_configs "cxl-device" ${USER} "device-cidata.iso"
