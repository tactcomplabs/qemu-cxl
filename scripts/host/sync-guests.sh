#!/bin/bash
# Copy the guest-side inputs from this repo into the running guests' home
# directories: scripts/guest (to ~/scripts), the openshmem-npbs submodule (to
# ~/openshmem-npbs) and tests/shmem/shmem_cxl_rma.c (to ~). Safe to re-run
# after editing any of them; files built in the guests are left alone.
#
# Both VMs must be running on the custom kernel (the user account is created by
# cloud-init on their first boot). Guests are reached through the per-user
# ssh-forward ports from vm-env.sh. If ~/.ssh/config has the cxl-host and
# cxl-device entries from README.md, they are used, so their IdentityFile
# applies; otherwise $USER@localhost is used and each password is asked once.
#
# Usage: ./sync-guests.sh [--host-only|--device-only]

set -euo pipefail

REPO_ROOT=$(git rev-parse --show-toplevel)
source "$(dirname "${BASH_SOURCE[0]}")/vm-env.sh"

GUESTS=(host device)
while [[ $# -gt 0 ]]; do
    case "$1" in
        --host-only)
            GUESTS=(host)
            shift
            ;;
        --device-only)
            GUESTS=(device)
            shift
            ;;
        -h | --help)
            sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//' >&2
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

NPB_SRC=$REPO_ROOT/openshmem-npbs
SHMEM_TEST=$REPO_ROOT/tests/shmem/shmem_cxl_rma.c

if [[ ! -e $NPB_SRC/fshmem/fshmem.c ]]; then
    echo "Initializing openshmem-npbs submodule"
    git -C "$REPO_ROOT" submodule update --init openshmem-npbs
fi

# One multiplexed connection per guest, so the password is asked once each
CTL_DIR=$(mktemp -d)
cleanup() {
    for sock in "$CTL_DIR"/*; do
        [[ -S $sock ]] && ssh -S "$sock" -O exit localhost 2>/dev/null || true
    done
    rm -rf "$CTL_DIR"
}
trap cleanup EXIT

sync_guest() {
    local guest=$1
    local port ctl ssh_cmd dest
    port=$(vm_ssh_port "$guest")
    ctl=$CTL_DIR/$guest

    # The cxl-<guest> alias from ~/.ssh/config, if it points at this port
    if [[ $(ssh -G "cxl-$guest" 2>/dev/null | awk '$1 == "port" { print $2 }') == "$port" ]]; then
        dest=cxl-$guest
        ssh_cmd="ssh -S $ctl"
    else
        dest=$USER@localhost
        ssh_cmd="ssh -p $port -S $ctl"
    fi

    echo "== cxl-$guest ($dest, port $port)"
    if ! $ssh_cmd -o ConnectTimeout=5 -M -fN "$dest"; then
        echo "Cannot ssh to cxl-$guest on localhost:$port; check that the VM" \
             "is running (scripts/host/start-$guest.sh) and your login works." >&2
        return 1
    fi

    rsync -a "$REPO_ROOT/scripts/guest/" "$dest:~/scripts" -e "$ssh_cmd"
    rsync -a --exclude .git "$NPB_SRC" "$dest:~" -e "$ssh_cmd"
    rsync -a "$SHMEM_TEST" "$dest:~" -e "$ssh_cmd"
}

for guest in "${GUESTS[@]}"; do
    sync_guest "$guest"
done
echo "Done. Next, in each guest: ./scripts/build-all.sh (see README)"
