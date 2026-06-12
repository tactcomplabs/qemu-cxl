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
L1_IMAGE=$REPO_ROOT/type2_repro/l1/drives/ubuntu-24.04-server-cloudimg-amd64.qcow2
SEED_IMAGE=$REPO_ROOT/type2_repro/l1/drives/seed.img
N_CPUS=8 # originally 32, but might be a lot on the shared system...

# ORIGINAL HOST QEMU INVOCATION
#$QEMU_X86_64_BIN \
#  --enable-kvm \
#  -cpu host \
#  -M q35,cxl=on \
#  -m 8G,maxmem=16G,slots=8 \
#  -smp $N_CPUS \
#  -nographic \
#  -hda $L1_IMAGE \
#  -device intel-iommu \
#  -object memory-backend-ram,id=vmem0,share=on,size=256M \
#  -device pxb-cxl,bus_nr=12,bus=pcie.0,id=cxl.1 \
#  -device cxl-rp,port=0,bus=cxl.1,id=root_port13,chassis=0,slot=2 \
#  -device cxl-accel,bus=root_port13,volatile-memdev=vmem0,id=cxl-accel0 \
#  nM cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=4G

# ORIGINAL TESTING INVOCATION (TO BUILD AND INSTALL KERNEL)
$QEMU_X86_64_BIN \
  --enable-kvm \
  -M q35,cxl=on \
  -cpu host \
  -m 8G \
  -smp $N_CPUS \
  -device virtio-net-pci,netdev=net0 \
  -netdev user,id=net0,hostfwd=tcp::2024-:22 \
  -drive if=virtio,format=qcow2,file=$L1_IMAGE \
  -drive if=virtio,format=raw,file=$SEED_IMAGE

# (not sure if moving from -hda to -drive for L1_IMAGE will break anything)
# COMBINED INVOCATION TO USE AFTER INSTALLING CUSTOM KERNEL
#$QEMU_X86_64_BIN
# --enable-kvm \
# -M q35,cxl=on \
# -cpu host \
# -m 8G \
# -smp $N_CPUS \
# -device virtio-net-pci,netdev=net0 \
# -netdev user,id=net0,hostfwd=tcp::2024-:22 \
# -drive if=virtio,format=qcow2,file=$L1_IMAGE \
# -drive if=virtio,format=raw,file=$SEED_IMAGE \
# -nographic \
# -device intel-iommu \
# -object memory-backend-ram,id=vmem0,share=on,size=256M \
# -device pxb-cxl,bus_nr=12,bus=pcie.0,id=cxl.1 \
# -device cxl-rp,port=0,bus=cxl.1,id=root_port13,chassis=0,slot=2 \
# -device cxl-accel,bus=root_port13,volatile-memdev=vmem0,id=cxl-accel0 \
# nM cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=4G
