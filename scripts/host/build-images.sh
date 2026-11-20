#!/bin/bash
set -eou pipefail

find_free_nbd() {
	local d
	for d in /sys/block/nbd*; do
		# /sys/block/nbdN/pid only exists while the device is connected
		if [[ ! -e $d/pid ]]; then
			echo "/dev/$(basename $d)"
			return 0
		fi
	done
	echo "No free /dev/nbd* device" >&2
	return 1
}

resize_img_and_download_modules() {
	local DISK_IMG=$1
	local OS_IMG=$2
	local KERNEL_DIR=$3
	local OS_IMG_FORMAT=$4
	local HOST_NAME=$5
	local NBD_DEV
	# Create disk image, backed by original Ubuntu image
	echo "Creating ${DISK_IMG} with max size 20GB"
	qemu-img create -f qcow2 -b ${OS_IMG} -F ${OS_IMG_FORMAT} ${DISK_IMG} 20G
	sudo modprobe nbd max_part=16
	NBD_DEV=$(find_free_nbd)
	echo "Using ${NBD_DEV}"
	# Always unmount/disconnect, even if a later step fails
	trap 'sudo umount /mnt/guest 2>/dev/null || true; sudo qemu-nbd --disconnect '"${NBD_DEV}"' >/dev/null 2>&1 || true' EXIT
	# Mount disk to expand main partition past 2GB
	sudo qemu-nbd --connect ${NBD_DEV} ${DISK_IMG}
	sudo growpart ${NBD_DEV} 1
	sudo e2fsck -f ${NBD_DEV}p1
	sudo resize2fs ${NBD_DEV}p1
	# Install kernel modules to guest
	echo "Installing kernel modules to guest"
	sudo mount ${NBD_DEV}p1 /mnt/guest
	cd $KERNEL_DIR
	sudo make ${MOD_MAKE_ARGS} modules_install INSTALL_MOD_STRIP=1 INSTALL_MOD_PATH=/mnt/guest
	cd - > /dev/null
	# Unmount and disconnect device
	# riscv boots via UEFI and GRUB from the guest disk, so the image needs the
	# kernel and a default GRUB entry for it
	if [[ $ARCH == "riscv" ]]; then
		echo "Installing kernel Image and GRUB entry to guest"
		sudo install -m 0644 ${KERNEL_DIR}/arch/riscv/boot/Image /mnt/guest/boot/Image-cxl
		sudo tee /mnt/guest/boot/grub/custom.cfg > /dev/null << 'GRUBEOF'
menuentry 'CXL kernel (RISC-V)' --id cxl-kernel {
	search --no-floppy --file --set=root /boot/Image-cxl
	linux /boot/Image-cxl root=/dev/vda1 ro rootwait earlycon=uart8250,mmio,0x10000000 console=uart8250,mmio,0x10000000 console=ttyS0 ignore_loglevel
}
set default=cxl-kernel
set timeout=3
GRUBEOF
		echo "Installing cloud-init seed for ${HOST_NAME}"
		sudo mkdir -p /mnt/guest/var/lib/cloud/seed/nocloud-net
		sudo tee /mnt/guest/var/lib/cloud/seed/nocloud-net/user-data > /dev/null << SEEDEOF
#cloud-config
users:
  - name: ${USER}
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    lock_passwd: false
password: password
chpasswd:
  list: |
    ${USER}:password
  expire: false
hostname: ${HOST_NAME}
ssh_pwauth: true
SEEDEOF
		sudo tee /mnt/guest/var/lib/cloud/seed/nocloud-net/meta-data > /dev/null << SEEDEOF
instance-id: ${HOST_NAME}
local-hostname: ${HOST_NAME}
SEEDEOF
	fi
	echo "Unmounting and disconnecting block device"
	sudo umount /mnt/guest
	sudo qemu-nbd --disconnect ${NBD_DEV}
	trap - EXIT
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
}

ARCH="x86"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --riscv)
      ARCH="riscv"
      shift
      ;;
    --x86)
      ARCH="x86"
      shift
      ;;
    *)
      echo "Unknown option: $1"
      exit 1
      ;;
  esac
done

MOD_MAKE_ARGS=""
REPO_ROOT=$(git rev-parse --show-toplevel)
IMAGE_DIR=${REPO_ROOT}/images

cd ${IMAGE_DIR}
check_prerequisites

if [[ $ARCH == "x86" ]]; then
	KERNEL_DIR=${REPO_ROOT}/kernel
	OS_IMG="ubuntu-24.04-server-cloudimg-amd64.img"
	OS_IMG_FORMAT="qcow2"
	download_ubuntu_img ${OS_IMG} "https://cloud-images.ubuntu.com/releases/24.04/release/${OS_IMG}"
	DEVICE_DISK="device-disk-x86.qcow2"
	HOST_DISK="host-disk-x86.qcow2"
else
	KERNEL_DIR=${REPO_ROOT}/kernel
	MOD_MAKE_ARGS="ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu-"
	OS_IMG="ubuntu-24.04.5-preinstalled-server-riscv64.img"
	OS_IMG_FORMAT="raw"
	download_ubuntu_img_riscv ${OS_IMG} "https://cdimage.ubuntu.com/releases/24.04/release/${OS_IMG}.xz"
	DEVICE_DISK="device-disk-riscv.qcow2"
	HOST_DISK="host-disk-riscv.qcow2"
fi

resize_img_and_download_modules ${DEVICE_DISK} ${OS_IMG} ${KERNEL_DIR} ${OS_IMG_FORMAT} cxl-device
resize_img_and_download_modules ${HOST_DISK} ${OS_IMG} ${KERNEL_DIR} ${OS_IMG_FORMAT} cxl-host
create_cloud_configs "cxl-host" ${USER} "host-cidata.iso"
create_cloud_configs "cxl-device" ${USER} "device-cidata.iso"
