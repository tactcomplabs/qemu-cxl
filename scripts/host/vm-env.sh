# Source this file; do not execute it.
#
# Per-user VM settings shared by the launch scripts and sync-guests.sh.
#
# Usage:
#   source "$(dirname "${BASH_SOURCE[0]}")/vm-env.sh"
#   port=$(vm_ssh_port host|device)
#   cxl_mem_size_check "$CXL_MEM_SIZE" || exit 1

# Default size of each guest's cxl-accel memdev. Both VMs must use the same
# size: each guest's window is sized from its own memdev, but serviced by the
# peer's, so accesses past the smaller one fail (and read garbage under KVM).
CXL_MEM_SIZE_DEFAULT=256M

# Host-side TCP port forwarded to the guest's sshd.
# A static port is problematic if two users run VMs at the same time, so
# "randomly" pick one in [1024-49151] from the UID. It is deterministic so it
# can be listed in ~/.ssh/config. The host VM's +1 keeps it from colliding with
# the device VM's port. Fine, since none of our UIDs are consecutive mod 48127.
vm_ssh_port() {
    case $1 in
        host)   echo $(((1 + UID) % 48127 + 1024)) ;;
        device) echo $((UID % 48127 + 1024)) ;;
        *)
            echo "vm_ssh_port: unknown guest '$1'" >&2
            return 1
            ;;
    esac
}

# Validate a cxl-accel memdev size (QEMU size syntax, M or G suffix).
# - It must be a multiple of 256 MiB: the DVSEC range size registers, which the
#   guest driver reads the size from, only carry bits 31:28 of the low half.
# - It should be a power of two of at most 2 GiB: BAR 5 (the local view,
#   /dev/cxl_accel_local0) is a 32-bit, power-of-two BAR, so QEMU clips it and
#   the guest can't map the whole memdev locally. Warn only, since the peer
#   window itself still works.
cxl_mem_size_check() {
    local size=$1 mib
    case $size in
        *[!0-9]*[MmGg] | [MmGg] | *[!0-9MmGg]*)
            echo "cxl_mem_size_check: '$size' is not a size like 256M or 1G" >&2
            return 1
            ;;
        *[Mm]) mib=$((10#${size%?})) ;;
        *[Gg]) mib=$((10#${size%?} * 1024)) ;;
        *)
            echo "cxl_mem_size_check: '$size' needs an M or G suffix" >&2
            return 1
            ;;
    esac
    if ((mib == 0 || mib % 256 != 0)); then
        echo "cxl_mem_size_check: '$size' is not a nonzero multiple of 256M" >&2
        return 1
    fi
    # The launch scripts set cxl-fmw.0.size=4G; the region has to fit in it
    if ((mib > 4096)); then
        echo "cxl_mem_size_check: '$size' does not fit the 4G CXL fixed" \
             "memory window (cxl-fmw.0.size in the launch scripts)" >&2
        return 1
    fi
    if ((mib > 2048 || (mib & (mib - 1)) != 0)); then
        echo "warning: cxl memdev size '$size' is not a power of two <= 2G;" \
             "BAR 5 (/dev/cxl_accel_local0) will be clipped by QEMU" >&2
        sleep 4 # Give user time to read warning
    fi
}
