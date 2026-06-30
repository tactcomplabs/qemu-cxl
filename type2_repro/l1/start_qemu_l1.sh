#!/bin/bash

set -e

if [[ $EUID > 0 ]]; then
  echo "Must run as root to use kvm (?)"
  exit
fi

#if [[ $EUID = 0 ]]; then
#  LOCAL_HOME="/home/dfox"
#  LOCAL_WORK=$LOCAL_HOME/qemu-cxl/type2_repro/l1/
#fi

REPO_ROOT=$(git rev-parse --show-toplevel)

QEMU_BUILD_DIR=$REPO_ROOT/../cxl-qemu-host/build
QEMU_X86_64_BIN=$QEMU_BUILD_DIR/qemu-system-x86_64
L1_IMAGE=$REPO_ROOT/type2_repro/l1/drives/l1-disk.qcow2
CI_DATA_IMAGE=$REPO_ROOT/type2_repro/l1/drives/cidata.iso
KERNEL_IMAGE=$REPO_ROOT/../kernel-l1/arch/x86_64/boot/bzImage
N_CPUS=8 # originally 32, but might be a lot on the shared system...

#  -append "root=/dev/vda1 console=ttyS0 intel_iommu=on iommu=pt kvm-intel.nested=1" \
# Colby's invocation (modified slightly for variables)
$QEMU_X86_64_BIN \
  -accel kvm,kernel-irqchip=split \
  -machine q35,cxl=on \
  -m 16G,maxmem=32G \
  -smp 8 \
  -cpu host \
  -kernel $KERNEL_IMAGE \
  -append "root=/dev/vda1 console=ttyS0 kvm-intel.nested=1 iommu=pt intel_iommu=on pcie_acs_override=downstream,multifunction" \
  -drive id=disk0,file=$L1_IMAGE,if=none \
  -device intel-iommu,intremap=on,caching-mode=on \
  -device virtio-blk-pci,drive=disk0,bootindex=1,bus=pcie.0 \
  -object memory-backend-ram,id=cxl-mem0,size=256M \
  -object memory-backend-ram,id=cxl-lsa0,size=1M \
  -device pxb-cxl,bus_nr=52,bus=pcie.0,id=cxl.1 \
  -device cxl-rp,port=0,bus=cxl.1,id=root_port0,chassis=0,slot=2 \
  -device cxl-accel,bus=root_port0,memdev=cxl-mem0,lsa=cxl-lsa0,id=cxl-accel0 \
  -M cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=4G \
  -device virtio-net-pci,netdev=net0,bus=pcie.0 \
  -netdev user,id=net0,hostfwd=tcp::2024-:22 \
  -drive file=$CI_DATA_IMAGE,media=cdrom,if=none,id=cdrom0 \
  -device virtio-blk-pci,drive=cdrom0,bus=pcie.0
