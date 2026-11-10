#!/bin/bash

set -e
REPO_ROOT=$(git rev-parse --show-toplevel)
source "$(dirname "${BASH_SOURCE[0]}")/kernel-env.sh"

# Uses kernel/build/x86/arch/x86/boot/bzImage if kernel/build exists, else the in-tree build
kernel_select_arch x86

# File paths to images
QEMU_BUILD_DIR=$REPO_ROOT/qemu/build
QEMU_X86_64_BIN=$QEMU_BUILD_DIR/qemu-system-x86_64
HOST_DISK_IMAGE=$REPO_ROOT/images/host-disk.qcow2
IMAGE_FILE=$REPO_ROOT/images/host-cidata.iso
N_CPUS=8

# Using a static port is problematic if two users run a VM at the same time
# "Randomly" pick a port in [1024-49151] to avoid collisions
# Make deterministic so we know what port to list in ~/.ssh/config
# Spurious +1 is to ensure that this doesn't conflict with ./start-device
# Fine, since none of our UIDs are consecutive mod 48127
HOST_PORT=$(((1 + $UID) % 48127 + 1024))

# Server socket on host that device will connect() to
SOCKET_PATH="/tmp/cxl-accel-${USER}.sock"

# Private L2 link between the two guests, used by the OpenSHMEM launcher
# (see docs/openshmem_npb.md). This VM listens on the socket; the MACs differ
# because both VMs share the segment.
NET_SOCKET_PATH="/tmp/cxl-net-${USER}.sock"
NET_MAC="52:54:00:c1:00:01"

# QMP control socket for driving the test hooks via qom-set
QMP_PATH="/tmp/cxl-accel-${USER}-host-qmp.sock"

# Log file to dump trace events to
LOG_PATH="/tmp/cxl-host-${USER}.log"

# QEMU device to launch
# There's currently a cxl_accel_test device, which is identical to cxl_accel
# The only difference is the test device has QMP hooks to initiate device requests
DEVICE_NAME="cxl-accel"

# cloud-init fails to run when booting with the custom kernel
# This means we can't use our provided login credentials and will be locked out of the machine
# Boot with QEMU's default bootloader/kernel for the first run, use custom kernel for the rest
# Invoke with ./start-host.sh --first-run
IS_FIRST_RUN=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --first-run)
      IS_FIRST_RUN=true
      shift
      ;;
    --debug)
        DEVICE_NAME="cxl-accel-test"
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
  -device $DEVICE_NAME,bus=root_port0,memdev=cxl-mem0,lsa=cxl-lsa0,id=cxl-accel0,socket-path=${SOCKET_PATH},socket-role="host" \
  -M cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=4G \
  -device virtio-net-pci,netdev=net0,bus=pcie.0 \
  -netdev user,id=net0,hostfwd=tcp::$HOST_PORT-:22 \
  -device virtio-net-pci,netdev=net1,mac=$NET_MAC,bus=pcie.0 \
  -netdev stream,id=net1,server=on,addr.type=unix,addr.path=$NET_SOCKET_PATH \
  -drive file=$IMAGE_FILE,media=cdrom,if=none,id=cdrom0 \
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
  -device $DEVICE_NAME,bus=root_port0,memdev=cxl-mem0,lsa=cxl-lsa0,id=cxl-accel0,socket-path=$SOCKET_PATH,socket-role="host" \
  -M cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=4G \
  -device virtio-net-pci,netdev=net0,bus=pcie.0 \
  -netdev user,id=net0,hostfwd=tcp::$HOST_PORT-:22 \
  -device virtio-net-pci,netdev=net1,mac=$NET_MAC,bus=pcie.0 \
  -netdev stream,id=net1,server=on,addr.type=unix,addr.path=$NET_SOCKET_PATH \
  -qmp unix:${QMP_PATH},server,nowait \
  -trace cxl_accel_* \
  -nographic 2> $LOG_PATH
fi
