# Source this file; do not execute it.
#
# Per-user VM settings shared by the launch scripts and sync-guests.sh.
#
# Usage:
#   source "$(dirname "${BASH_SOURCE[0]}")/vm-env.sh"
#   port=$(vm_ssh_port host|device)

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
