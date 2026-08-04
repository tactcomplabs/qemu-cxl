#!/bin/bash

set -e
REPO_ROOT=$(git rev-parse --show-toplevel)

# File paths to images
QEMU_BUILD_DIR=$REPO_ROOT/qemu-host/build
QEMU_X86_64_BIN=$QEMU_BUILD_DIR/qemu-system-x86_64
KERNEL_IMAGE=$REPO_ROOT/kernel-l1/arch/x86_64/boot/bzImage
HOST_DISK_IMAGE=$REPO_ROOT/images/host-disk.qcow2
CLOUD_CONFIG_FILE=$REPO_ROOT/images/host-cidata.iso
N_CPUS=8

# Play nice with host ports
HOST_PORT=2023
case "$USER" in
	"dfox")
		HOST_PORT=2024
		;;
	"cendres")
		HOST_PORT=2025
		;;
	"ckeller")
		HOST_PORT=2026
		;;
esac

HOST_CID=3

while [[ $# -gt 0 ]]; do
  case "$1" in
    --first-run)
      IS_FIRST_RUN=true
      shift
      ;;
    *)
      echo "Unknown option: $1"
      exit 1
      ;;
  esac
done

# Colby's invocation (modified slightly for variables)
if [[ $IS_FIRST_RUN == true ]]; then 
$QEMU_X86_64_BIN \
  -machine q35,cxl=on \
  -m 8G \
  -smp $N_CPUS \
  -cpu host \
  -accel kvm,kernel-irqchip=split \
  -drive id=disk0,file=$HOST_DISK_IMAGE,if=none \
  -device intel-iommu,intremap=on,caching-mode=on \
  -device virtio-blk-pci,drive=disk0,bootindex=1,bus=pcie.0 \
  -object memory-backend-ram,id=cxl-mem0,size=256M \
  -object memory-backend-ram,id=cxl-lsa0,size=1M \
  -device pxb-cxl,bus_nr=52,bus=pcie.0,id=cxl.1 \
  -device cxl-rp,port=0,bus=cxl.1,id=root_port0,chassis=0,slot=2 \
  -device cxl-accel,bus=root_port0,memdev=cxl-mem0,lsa=cxl-lsa0,id=cxl-accel0 \
  -M cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=4G \
  -netdev user,id=net0,hostfwd=tcp::$HOST_PORT-:22 \
  -device virtio-net-pci,netdev=net0,bus=pcie.0 \
  -device vhost-vsock-pci,guest-cid=$HOST_CID,bus=pcie.0 \
  -drive file=$CLOUD_CONFIG_FILE,media=cdrom,if=none,id=cdrom0 \
  -device virtio-blk-pci,drive=cdrom0,bus=pcie.0 \
  -nographic
else
$QEMU_X86_64_BIN \
  -machine q35,cxl=on \
  -m 8G \
  -smp $N_CPUS \
  -cpu host \
  -accel kvm,kernel-irqchip=split \
  -kernel $KERNEL_IMAGE \
  -append "root=/dev/vda1 console=ttyS0 kvm-intel.nested=1 iommu=pt intel_iommu=on pcie_acs_override=downstream,multifunction" \
  -drive id=disk0,file=$HOST_DISK_IMAGE,if=none \
  -device intel-iommu,intremap=on,caching-mode=on \
  -device virtio-blk-pci,drive=disk0,bootindex=1,bus=pcie.0 \
  -object memory-backend-ram,id=cxl-mem0,size=256M \
  -object memory-backend-ram,id=cxl-lsa0,size=1M \
  -device pxb-cxl,bus_nr=52,bus=pcie.0,id=cxl.1 \
  -device cxl-rp,port=0,bus=cxl.1,id=root_port0,chassis=0,slot=2 \
  -device cxl-accel,bus=root_port0,memdev=cxl-mem0,lsa=cxl-lsa0,id=cxl-accel0 \
  -M cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=4G \
  -netdev user,id=net0,hostfwd=tcp::$HOST_PORT-:22 \
  -device virtio-net-pci,netdev=net0,bus=pcie.0 \
  -device vhost-vsock-pci,guest-cid=$HOST_CID,bus=pcie.0 \
  -drive file=$CLOUD_CONFIG_FILE,media=cdrom,if=none,id=cdrom0 \
  -device virtio-blk-pci,drive=cdrom0,bus=pcie.0 \
  -nographic
fi
