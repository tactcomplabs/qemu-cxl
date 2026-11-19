#!/bin/bash

set -eou pipefail

resize_img_and_download_modules() {
    local DISK_IMG=$1
	local OS_IMG=$2
	local OS_IMG_FORMAT=$3
    local MNT_POINT=$4

	# Create disk image, backed by original Ubuntu image
	echo "Creating ${DISK_IMG} with max size 20GB"
	qemu-img create -f qcow2 -b ${OS_IMG} -F ${OS_IMG_FORMAT} ${DISK_IMG} 20G

	# Mount disk to expand main partition past 2GB
	sudo modprobe nbd
	sudo qemu-nbd --connect /dev/nbd0 ${DISK_IMG}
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
	sudo qemu-nbd --disconnect /dev/nbd0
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

download_ubuntu_img_riscv() {
  # riscv64 preinstalled images are shipped compressed (.img.xz) and are raw
  # disk images, unlike the amd64 qcow2 cloud image, so this needs an extra
  # decompress step.
  local OS_IMG=$1
  local DOWNLOAD_URL=$2
  local OS_IMG_XZ="${OS_IMG}.xz"
  if [[ -f $OS_IMG ]]; then
	echo "Reusing Ubuntu image"
	return
  fi
  if [[ ! -f $OS_IMG_XZ ]]; then
	echo "Downloading Ubuntu riscv64 image from web"
	wget ${DOWNLOAD_URL}
  fi
  echo "Decompressing ${OS_IMG_XZ}"
  xz -dk ${OS_IMG_XZ}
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

	if [[ $ARCH == "riscv" ]] && ! command -v xz &> /dev/null; then
		echo "Missing xz: install with sudo apt install xz-utils"
		exit
	fi

	if [[ $ARCH == "riscv" ]] && ! command -v ${RISCV_CROSS_COMPILE}gcc &> /dev/null; then
		echo "Missing ${RISCV_CROSS_COMPILE}gcc: install with sudo apt install gcc-riscv64-linux-gnu"
		exit
	fi
}

# Usage: ./build-images.sh [--x86|--riscv]
#   Modules are installed from kernel/build/{x86,rv64} if kernel/build exists,
#   otherwise from the in-tree kernel build.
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

REPO_ROOT=$(git rev-parse --show-toplevel)
source "$(dirname "${BASH_SOURCE[0]}")/kernel-env.sh"
IMAGE_DIR=${REPO_ROOT}/images

kernel_select_arch ${ARCH}
kernel_require_built

cd ${IMAGE_DIR}
check_prerequisites

# x86 disks keep their original names; other arches are suffixed
if [[ $ARCH == "x86" ]]; then
	OS_IMG="ubuntu-24.04-server-cloudimg-amd64.img"
	OS_IMG_FORMAT="qcow2"
	download_ubuntu_img ${OS_IMG} "https://cloud-images.ubuntu.com/releases/24.04/release/${OS_IMG}"
	DEVICE_DISK="device-disk.qcow2"
	HOST_DISK="host-disk.qcow2"
else
	OS_IMG="ubuntu-24.04.5-preinstalled-server-riscv64.img"
	OS_IMG_FORMAT="raw"
	download_ubuntu_img_riscv ${OS_IMG} "https://cdimage.ubuntu.com/releases/24.04/release/${OS_IMG}.xz"
	DEVICE_DISK="device-disk-riscv.qcow2"
	HOST_DISK="host-disk-riscv.qcow2"
fi

resize_img_and_download_modules ${DEVICE_DISK} ${OS_IMG} ${OS_IMG_FORMAT} "/mnt/guest"
resize_img_and_download_modules ${HOST_DISK} ${OS_IMG} ${OS_IMG_FORMAT} "/mnt/guest"
create_cloud_configs "cxl-host" ${USER} "host-cidata.iso"
create_cloud_configs "cxl-device" ${USER} "device-cidata.iso"