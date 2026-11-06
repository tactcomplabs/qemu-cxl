# Source this file; do not execute it.
#
# Resolves where the kernel build artifacts live for a given target arch.
#
#   - If kernel/build does not exist, the kernel is built in-tree (the original
#     layout), and artifacts are under kernel/.
#   - If kernel/build exists, builds are out-of-tree, one directory per arch:
#       kernel/build/x86   (make O=... )
#       kernel/build/rv64  (make O=... ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu-)
#
# Usage:
#   source "$(dirname "${BASH_SOURCE[0]}")/kernel-env.sh"
#   kernel_select_arch x86|riscv
#
# Sets:
#   KERNEL_SRC          kernel source tree (kernel/)
#   KERNEL_BUILD_DIR    directory holding .config and build output
#   KERNEL_IMAGE        bootable kernel image for the arch
#   KERNEL_MAKE_ARGS    array of make arguments (O=, ARCH=, CROSS_COMPILE=)
#                       Use as: make -C "$KERNEL_SRC" "${KERNEL_MAKE_ARGS[@]}" <target>

RISCV_CROSS_COMPILE=${RISCV_CROSS_COMPILE:-riscv64-linux-gnu-}

kernel_select_arch() {
    local arch=$1
    local build_subdir image_rel
    local repo_root
    repo_root=${REPO_ROOT:-$(git rev-parse --show-toplevel)}

    KERNEL_SRC=$repo_root/kernel
    KERNEL_MAKE_ARGS=()

    case $arch in
        x86)
            build_subdir=x86
            image_rel=arch/x86/boot/bzImage
            ;;
        riscv)
            build_subdir=rv64
            image_rel=arch/riscv/boot/Image
            KERNEL_MAKE_ARGS+=(ARCH=riscv CROSS_COMPILE=$RISCV_CROSS_COMPILE)
            ;;
        *)
            echo "kernel_select_arch: unknown arch '$arch'" >&2
            return 1
            ;;
    esac

    if [[ -d $KERNEL_SRC/build ]]; then
        KERNEL_BUILD_DIR=$KERNEL_SRC/build/$build_subdir
        # kbuild refuses O= builds while the source tree has in-tree build state
        if [[ -e $KERNEL_SRC/.config ]]; then
            echo "kernel/build exists but kernel/.config is present; kbuild will refuse" \
                 "out-of-tree builds. Run 'make -C kernel mrproper' (back up .config first)." >&2
            return 1
        fi
        KERNEL_MAKE_ARGS+=(O=$KERNEL_BUILD_DIR)
    else
        KERNEL_BUILD_DIR=$KERNEL_SRC
    fi

    KERNEL_IMAGE=$KERNEL_BUILD_DIR/$image_rel
}

# Fail if the selected build dir has not been configured/built
kernel_require_built() {
    if [[ ! -f $KERNEL_BUILD_DIR/.config ]]; then
        echo "No kernel build found at $KERNEL_BUILD_DIR (missing .config)." >&2
        return 1
    fi
}
