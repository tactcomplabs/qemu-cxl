#!/bin/bash
set -e
REPO_ROOT=$(git rev-parse --show-toplevel)
source "$(dirname "${BASH_SOURCE[0]}")/kernel-env.sh"

# File paths to images
QEMU_BUILD_DIR=$REPO_ROOT/qemu/build
QEMU_RISCV64_BIN=$QEMU_BUILD_DIR/qemu-system-riscv64

HOST_DISK_IMAGE_RISCV=$REPO_ROOT/images/host-disk-riscv.qcow2

IMAGE_FILE=$REPO_ROOT/images/host-cidata.iso
N_CPUS=8
# Per-user ssh-forward port; see vm-env.sh
source "$(dirname "${BASH_SOURCE[0]}")/vm-env.sh"
HOST_PORT=$(vm_ssh_port host)
# Server socket on host that device will connect() to
SOCKET_PATH="/tmp/cxl-accel-${USER}.sock"

# Private L2 link between the two guests, used by the OpenSHMEM launcher.
# This VM listens on the socket.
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
# Invoke with ./start-host.sh --first-run [--riscv|--x86]
EDK2_CODE=${EDK2_CODE:-$HOME/fw/ext/usr/share/qemu-efi-riscv64/RISCV_VIRT_CODE.fd}
EDK2_VARS=${EDK2_VARS:-$HOME/fw/vars-host.fd}

while [[ $# -gt 0 ]]; do
  case "$1" in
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

QEMU_BIN=$QEMU_RISCV64_BIN
HOST_DISK_IMAGE=$HOST_DISK_IMAGE_RISCV

# Resolves KERNEL_IMAGE for this arch (in-tree or kernel/build/rv64)
kernel_select_arch riscv

QEMU_ARGS=(-m 8G -smp $N_CPUS)

QEMU_ARGS+=(
  -machine virt,acpi=on,cxl=on,aia=aplic-imsic
  -cpu rv64
)

QEMU_ARGS+=(
  -drive id=disk0,index=0,file=$HOST_DISK_IMAGE,if=none
)

QEMU_ARGS+=(
  -device virtio-blk-pci,drive=disk0,bootindex=1,bus=pcie.0
  -object memory-backend-ram,id=cxl-mem0,size=256M
  -object memory-backend-ram,id=cxl-lsa0,size=1M
  -device pxb-cxl,bus_nr=52,bus=pcie.0,id=cxl.1
  -device cxl-rp,port=0,bus=cxl.1,id=root_port0,chassis=0,slot=2
  -device $DEVICE_NAME,bus=root_port0,memdev=cxl-mem0,lsa=cxl-lsa0,id=cxl-accel0,socket-path=$SOCKET_PATH,socket-role="host"
  -M cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=4G
  -device virtio-net-pci,netdev=net0,bus=pcie.0
  -netdev user,id=net0,hostfwd=tcp::$HOST_PORT-:22
)

QEMU_ARGS+=(-device virtio-rng-pci,bus=pcie.0)

# Private L2 link to the device VM, used by the OpenSHMEM launcher
QEMU_ARGS+=(
  -device virtio-net-pci,netdev=net1,mac=$NET_MAC,bus=pcie.0
  -netdev stream,id=net1,server=on,addr.type=unix,addr.path=$NET_SOCKET_PATH
)

QEMU_ARGS+=(
  -drive if=pflash,format=raw,unit=0,readonly=on,file=$EDK2_CODE
  -drive if=pflash,format=raw,unit=1,file=$EDK2_VARS
)

QEMU_ARGS+=(
  -qmp unix:${QMP_PATH},server,nowait
  -trace cxl_accel_*
  -nographic
)

$QEMU_BIN "${QEMU_ARGS[@]}" 2>$LOG_PATH
