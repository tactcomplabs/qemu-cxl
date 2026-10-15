#!/bin/bash
# Run inside a guest (after the cxl_accel driver is loaded) to let non-root
# users open the cxl-accel chardevs. Installs a udev rule so the permissions
# are reapplied whenever the device nodes are recreated (driver reload, reboot).

set -e

GROUP=cxl
DEVICES=(/dev/cxl_accel0 /dev/cxl_accel_local0)
UDEV_RULE=/etc/udev/rules.d/99-cxl-accel.rules

for dev in "${DEVICES[@]}"; do
    if [ ! -c "$dev" ]; then
        echo "error: $dev not found; is the cxl_accel driver loaded?" >&2
        exit 1
    fi
done

if ! getent group "$GROUP" >/dev/null; then
    sudo groupadd "$GROUP"
fi

for user in "$USER" root; do
    if ! id -nG "$user" | tr ' ' '\n' | grep -qx "$GROUP"; then
        sudo usermod -aG "$GROUP" "$user"
    fi
done

# Persist the permissions across driver reloads and reboots
echo "KERNEL==\"cxl_accel*\", GROUP=\"$GROUP\", MODE=\"0660\"" |
    sudo tee "$UDEV_RULE" >/dev/null
sudo udevadm control --reload-rules

# Also fix the nodes that already exist; the rule only applies to new ones
sudo chgrp "$GROUP" "${DEVICES[@]}"
sudo chmod g+rw "${DEVICES[@]}"

ls -l "${DEVICES[@]}"

# Group membership only applies to new login sessions, and a script can't
# change its parent shell's groups, so this has to be done by the caller.
if ! id -nG | tr ' ' '\n' | grep -qx "$GROUP"; then
    echo "Run 'newgrp $GROUP' (or log out and back in) to pick up the new group."
fi
