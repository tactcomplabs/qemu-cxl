#!/bin/bash
# Configure and build the qemu and kernel submodules; create images/ dir
#
# Usage: ./prepare-host.sh [--debug] [--riscv] [--nprocs=<n>]
#   --debug   configure qemu to enable debugging
#   --riscv   configure and build for riscv guests; default build is x86
#   --nprocs  number of procs used to build qemu and kernel; default is 4
#
#   This script opts not to modify the user's .bashrc file; it will export
#   the qemu build directory to user's PATH, but for subsequent sessions
#   the user should append it manually
#
#   Be warned that kernel compilation may last several hours, especially
#   with low proc count.

set -eou pipefail

REPO_ROOT=$(git rev-parse --show-toplevel)
QEMU_ROOT=$REPO_ROOT/qemu
KERNEL_ROOT=$REPO_ROOT/kernel
RISCV=0
DEBUG=0
NPROCS=4

usage() {
  sed -n '4,7p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 1
}

for arg in "$@"; do
  case "$arg" in
  --riscv) RISCV=1 ;;
  --debug) DEBUG=1 ;;
  --nprocs=*) NPROCS="${arg#--nprocs=}" ;;
  -h | --help) usage ;;
  *)
    echo "Unknown argument: $arg" >&2
    usage
    ;;
  esac
done

QEMU_CONFIG_ARGS=()

QEMU_CONFIG_ARGS+=("--target-list=x86_64-softmmu,riscv64-softmmu")
QEMU_CONFIG_ARGS+=("--disable-docs")

if [ "$DEBUG" -eq 1 ]; then
  QEMU_CONFIG_ARGS+=("--enable-debug")
fi

cd $REPO_ROOT

if [ "$RISCV" -eq 1 ]; then
  git checkout riscv
  git submodule update --recursive
fi

cd $QEMU_ROOT
mkdir build && cd build
../configure "${QEMU_CONFIG_ARGS[@]}"
make -j $NPROCS
export PATH=$PWD:$PATH

cd $KERNEL_ROOT
if [ "$RISCV" -eq 1 ]; then
  make ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- cxl_riscv_defconfig
  make ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- -j $NPROCS Image modules
else
  make olddefconfig
  make -j $NPROCS
fi

cd $REPO_ROOT
mkdir -p images
