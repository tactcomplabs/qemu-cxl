#!/bin/bash

if [[ $EUID > 0 ]]; then
  echo "Must run as root to use kvm (?)"
  exit
fi

if [[ $EUID = 0 ]]; then
  LOCAL_HOME="/home/dfox"
  LOCAL_WORK=$LOCAL_HOME/cxl_work/type2_test/l1
fi

QEMU_BUILD_DIR=$LOCAL_HOME/cxl-qemu-host/build
QEMU_X86_64_BIN=$QEMU_BUILD_DIR/qemu-system-x86_64
#L1_IMAGE=$LOCAL_WORK/ubuntu_l1.img
L1_IMAGE=$LOCAL_WORK/drives/ubuntu-24.04-server-cloudimg-amd64.qcow2
SEED_IMAGE=$LOCAL_WORK/drives/seed.img
KERNEL_IMAGE=$LOCAL_WORK/l1_v2_borrowed_config_bzImage
N_CPUS=16 # originally 32, but might be a lot on the shared system...
# Commented options for debugging:
# -serial stdio -D /tmp/log.txt
# Added in -kernel and -boot option, if it doesn't work may have to install
#  -kernel $KERNEL_IMAGE \
#  -boot menu=on \
#  --append "console=tty0 console=ttyS0" \
# kernel INSIDE guest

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
#$QEMU_X86_64_BIN \
# --enable-kvm \
# -M q35,cxl=on \
# -cpu host \
# -m 8G \
# -smp 8 \
# -device virtio-net-pci,netdev=net0 \
# -netdev user,id=net0,hostfwd=tcp::2024-:22 \
# -drive if=virtio,format=qcow2,file=$L1_IMAGE \
# -drive if=virtio,format=raw,file=$SEED_IMAGE

# (not sure if moving from -hda to -drive for L1_IMAGE will break anything)
# COMBINED INVOCATION TO USE AFTER INSTALLING CUSTOM KERNEL
$QEMU_X86_64_BIN \
  --enable-kvm \
  -M q35,cxl=on \
  -cpu host \
  -m 8G \
  -smp 8 \
  -device virtio-net-pci,netdev=net0 \
  -netdev user,id=net0,hostfwd=tcp::2024-:22 \
  -drive if=virtio,format=qcow2,file=$L1_IMAGE \
  -drive if=virtio,format=raw,file=$SEED_IMAGE \
  -nographic \
  -device intel-iommu \
  -object memory-backend-ram,id=vmem0,share=on,size=256M \
  -device pxb-cxl,bus_nr=12,bus=pcie.0,id=cxl.1 \
  -device cxl-rp,port=0,bus=cxl.1,id=root_port13,chassis=0,slot=2 \
  -device cxl-accel,bus=root_port13,volatile-memdev=vmem0,id=cxl-accel0 \
  nM cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=4G

#  -cpu qemu64 \
#  -nographic \
