#!/bin/bash
set -e
REPO_ROOT=$(git rev-parse --show-toplevel)
source "$(dirname "${BASH_SOURCE[0]}")/kernel-env.sh"


# File paths to images
QEMU_BUILD_DIR=$REPO_ROOT/qemu/build
QEMU_X86_64_BIN=$QEMU_BUILD_DIR/qemu-system-x86_64
QEMU_RISCV64_BIN=$QEMU_BUILD_DIR/qemu-system-riscv64


HOST_DISK_IMAGE_X86=$REPO_ROOT/images/host-disk.qcow2
HOST_DISK_IMAGE_RISCV=$REPO_ROOT/images/host-disk-riscv.qcow2

IMAGE_FILE=$REPO_ROOT/images/host-cidata.iso
N_CPUS=8
# Per-user ssh-forward port; see vm-env.sh
source "$(dirname "${BASH_SOURCE[0]}")/vm-env.sh"
HOST_PORT=$(vm_ssh_port host)
# Server socket on host that device will connect() to
SOCKET_PATH="/tmp/cxl-accel-${USER}.sock"

# Private L2 link between the two guests, used by the OpenSHMEM launcher
# (x86 only for now). This VM listens on the socket.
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
IS_FIRST_RUN=false
ARCH="x86"
UEFI=false
EDK2_CODE=${EDK2_CODE:-$HOME/fw/ext/usr/share/qemu-efi-riscv64/RISCV_VIRT_CODE.fd}
EDK2_VARS=${EDK2_VARS:-$HOME/fw/vars-host.fd}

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
    --riscv)
      ARCH="riscv"
      shift
      ;;
    --x86)
      ARCH="x86"
      shift
      ;;
    --uefi)
      UEFI=true
      shift
      ;;
    *)
      echo "Unknown option: $1"
      exit 1
      ;;
  esac
done

if [[ $ARCH == "x86" ]]; then
  QEMU_BIN=$QEMU_X86_64_BIN
  HOST_DISK_IMAGE=$HOST_DISK_IMAGE_X86
else
  QEMU_BIN=$QEMU_RISCV64_BIN
  HOST_DISK_IMAGE=$HOST_DISK_IMAGE_RISCV
fi

# Resolves KERNEL_IMAGE for this arch (in-tree or kernel/build/{x86,rv64})
kernel_select_arch $ARCH

QEMU_ARGS=(-m 8G -smp $N_CPUS)

if [[ $ARCH == "x86" ]]; then
  QEMU_ARGS+=(
    -machine q35,cxl=on
    -cpu host
    -accel kvm,kernel-irqchip=split
  )
else
  # NOTE: cxl=on and the pxb-cxl/cxl-fmw topology below are proven on q35 in
  # this repo, but I can't confirm your QEMU fork wires up the same CXL
  # support for the riscv "virt" machine. Verify this boots before relying
  # on it. Also assumes TCG (no -accel kvm), since the host running this
  # isn't riscv.
  QEMU_ARGS+=(
    -machine virt,acpi=on,cxl=on,aia=aplic-imsic
    -cpu rv64
  )
fi

QEMU_ARGS+=(
  -drive id=disk0,index=0,file=$HOST_DISK_IMAGE,if=none
)

if [[ $ARCH == "x86" ]]; then
  # intel-iommu is x86/VT-d specific; riscv IOMMU emulation isn't wired up
  # here (would be something like riscv-iommu-pci if/when you need it).
  QEMU_ARGS+=(-device intel-iommu,intremap=on,caching-mode=on)
fi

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

if [[ $ARCH == "riscv" ]]; then
  QEMU_ARGS+=(-device virtio-rng-pci,bus=pcie.0)
fi

if [[ $ARCH == "x86" ]]; then
  # Private L2 link to the device VM, used by the OpenSHMEM launcher
  QEMU_ARGS+=(
    -device virtio-net-pci,netdev=net1,mac=$NET_MAC,bus=pcie.0
    -netdev stream,id=net1,server=on,addr.type=unix,addr.path=$NET_SOCKET_PATH
  )
fi

if [[ $ARCH == "riscv" && $UEFI == true ]]; then
  QEMU_ARGS+=(
    -drive if=pflash,format=raw,unit=0,readonly=on,file=$EDK2_CODE
    -drive if=pflash,format=raw,unit=1,file=$EDK2_VARS
  )
fi

if [[ $IS_FIRST_RUN == true ]]; then
  if [[ $ARCH == "riscv" ]]; then
	  QEMU_ARGS+=(-kernel $KERNEL_IMAGE -append "root=/dev/vda1 console=ttyS0 earlycon=sbi")
  fi
  QEMU_ARGS+=(
    -drive file=$IMAGE_FILE,media=cdrom,if=none,id=cdrom0,index=1
    -device virtio-blk-pci,drive=cdrom0,bus=pcie.0
    -nographic
  )
  # Colby's invocation (modified slightly for variables)
  $QEMU_BIN "${QEMU_ARGS[@]}"
else
  if [[ $ARCH == "x86" ]]; then
    QEMU_ARGS+=(
      -kernel $KERNEL_IMAGE
      -append "root=/dev/vda1 console=ttyS0 kvm-intel.nested=1 iommu=pt intel_iommu=on pcie_acs_override=downstream,multifunction"
    )
  else
    # kvm-intel.nested is x86-only; dropped for riscv.
    if [[ $UEFI == false ]]; then
      QEMU_ARGS+=(
        -kernel $KERNEL_IMAGE
        -append "root=/dev/vda1 console=ttyS0 earlycon=sbi"
      )
    fi
  fi
  QEMU_ARGS+=(
    -qmp unix:${QMP_PATH},server,nowait
    -trace cxl_accel_*
    -nographic
  )
  # Colby's invocation (modified slightly for variables)
  $QEMU_BIN "${QEMU_ARGS[@]}" 2> $LOG_PATH
fi
