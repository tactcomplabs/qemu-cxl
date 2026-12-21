# Source this file; do not execute it.
#
# Everything the host scripts need to know about the target architecture. Each
# branch of this repo (main: x86, riscv: RV64) has its own version of this file,
# which defines the same names, so that the scripts using it take no arch option.
#
# Usage:
#   source "$(dirname "${BASH_SOURCE[0]}")/arch-env.sh"
#
# The kernel is always built out-of-tree, in kernel/build/<arch>.

REPO_ROOT=${REPO_ROOT:-$(git rev-parse --show-toplevel)}

# Packages needed on the physical host (Ubuntu 24.04 names)
HOST_PACKAGES=(
  build-essential git python3 python3-venv ninja-build pkg-config
  libglib2.0-dev libpixman-1-dev libslirp-dev
  flex bison bc libssl-dev libelf-dev cpio rsync kmod dwarves zstd
  cloud-image-utils cloud-guest-utils e2fsprogs wget
)

# QEMU
QEMU_SRC=$REPO_ROOT/qemu
QEMU_BUILD_DIR=$QEMU_SRC/build
QEMU_BIN=$QEMU_BUILD_DIR/qemu-system-riscv64
QEMU_IMG=$QEMU_BUILD_DIR/qemu-img
QEMU_NBD=$QEMU_BUILD_DIR/qemu-nbd
# slirp backs the VMs' "-netdev user"; requiring it here makes a missing library
# a configure error instead of a failure to launch
QEMU_CONFIGURE_ARGS=(--target-list=riscv64-softmmu)

# Kernel. Use as: make -C "$KERNEL_SRC" "${KERNEL_MAKE_ARGS[@]}" <target>
KERNEL_SRC=$REPO_ROOT/kernel
KERNEL_BUILD_DIR=$KERNEL_SRC/build/rv64
KERNEL_IMAGE=$KERNEL_BUILD_DIR/arch/x86/boot/Image
KERNEL_CONFIG_ARGS=(ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- cxl_riscv_defconfig)
KERNEL_MAKE_ARGS=(O="$KERNEL_BUILD_DIR" ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu-)
KERNEL_TARGETS=(Image modules)

# Guest images, under images/
OS_IMG=ubuntu-24.04.5-preinstalled-server-riscv64.img
OS_IMG_FORMAT=raw
OS_IMG_URL=https://cdimage.ubuntu.com/releases/24.04/release/${OS_IMG}.xz
HOST_DISK=host-disk-riscv.qcow2
DEVICE_DISK=device-disk-riscv.qcow2

# Create or refresh $KERNEL_BUILD_DIR/.config.
#
# The config is not tracked, but is produced in the source tree and kbuild
# refuses out-of-tree builds while that file exists so it is moved to the build
# directory. An existing config in the build directory is kept; delete it to
# start from the tracked one again.
kernel_configure() {
  local tracked=$KERNEL_SRC/.config
  local config=$KERNEL_BUILD_DIR/.config
  mkdir -p "$KERNEL_BUILD_DIR" || return 1

  mkdir -p "$KERNEL_BUILD_DIR" || return 1
  if [[ -f $config ]]; then
    echo "Keeping existing kernel config $config"
    if [[ -f $tracked ]] && ! git -C "$KERNEL_SRC" diff --quiet HEAD -- .config; then
      echo "kernel/.config has local changes, and kbuild needs it gone." \
        "Move it to $config, or discard it, then rerun." >&2
      return 1
    fi
  elif [[ -f $tracked ]]; then
    cp "$tracked" "$config" || return 1
  else
    git -C "$KERNEL_SRC" show HEAD:.config >"$config.tmp" || return 1
    mv "$config.tmp" "$config" || return 1
  fi
  rm -f "$tracked"

  make -C "$KERNEL_SRC" "${KERNEL_CONFIG_ARGS[@]}"
}

# Fail if the kernel has not been built
kernel_require_built() {
  if [[ ! -f $KERNEL_BUILD_DIR/.config || ! -f $KERNEL_IMAGE ]]; then
    echo "No kernel build found at $KERNEL_BUILD_DIR; run scripts/host/prepare-host.sh." >&2
    return 1
  fi
}
