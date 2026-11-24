#!/bin/bash
# Run inside each guest once, after booting with the second NIC that
# scripts/host/start-{host,device}.sh attach. Sets up what the OpenSHMEM
# launcher (Open MPI's mpiexec) needs between the guests:
#   - a static address on the private guest-to-guest link
#   - /etc/hosts entries so cxl-host/cxl-device resolve to that link
#   - kernel.yama.ptrace_scope=0, so UCX's cma transport works between PEs on
#     the same guest
#   - passwordless ssh to the peer guest
#
# Usage: ./setup-shmem-net.sh <host|device>
# Run it in both guests; the ssh step needs the peer's network to be up, so
# re-run it in the first guest after the second one is set up.

set -euo pipefail

SUBNET=192.168.100
declare -A ADDR=([host]=$SUBNET.1 [device]=$SUBNET.2)
declare -A MAC=([host]=52:54:00:c1:00:01 [device]=52:54:00:c1:00:02)
NETPLAN=/etc/netplan/60-cxl-shmem.yaml
SYSCTL=/etc/sysctl.d/60-cxl-shmem.conf

if [ $# -ne 1 ] || [ -z "${ADDR[$1]:-}" ]; then
	echo "Usage: $0 <host|device>" >&2
	exit 1
fi
ROLE=$1
PEER=$([ "$ROLE" = host ] && echo device || echo host)

log() { echo -e "\n==> $*"; }

# --- Static address on the private link -------------------------------------
log "Configuring ${ADDR[$ROLE]}/24 on the NIC with MAC ${MAC[$ROLE]}"
if ! ip -o link | grep -qi "${MAC[$ROLE]}"; then
	echo "error: no NIC with MAC ${MAC[$ROLE]}; was the VM started by the" \
		"current scripts/host/start-$ROLE.sh?" >&2
	exit 1
fi
sudo tee "$NETPLAN" >/dev/null <<EOF
network:
  version: 2
  ethernets:
    cxl-shmem:
      match:
        macaddress: "${MAC[$ROLE]}"
      dhcp4: false
      addresses: [${ADDR[$ROLE]}/24]
EOF
sudo chmod 600 "$NETPLAN"
sudo netplan apply

# --- Name resolution ---------------------------------------------------------
# mpiexec runs on the hostnames, so they must resolve to the private link on
# both guests, never to a loopback alias such as 127.0.1.1
log "Mapping cxl-host/cxl-device to the private link in /etc/hosts"
sudo sed -i -E '/[[:space:]]cxl-(host|device)([[:space:]]|$)/d' /etc/hosts
printf '%s cxl-host\n%s cxl-device\n' "${ADDR[host]}" "${ADDR[device]}" |
	sudo tee -a /etc/hosts >/dev/null

# --- CMA between PEs on the same guest ----------------------------------------
log "Allowing process_vm_readv between same-user processes"
echo "kernel.yama.ptrace_scope = 0" | sudo tee "$SYSCTL" >/dev/null
sudo sysctl -q -p "$SYSCTL"

# --- Passwordless ssh to the peer ---------------------------------------------
log "Setting up ssh to cxl-$PEER"
mkdir -p ~/.ssh
chmod 700 ~/.ssh
[ -f ~/.ssh/id_ed25519 ] || ssh-keygen -q -t ed25519 -N "" -f ~/.ssh/id_ed25519
if ! grep -q '^Host cxl-host cxl-device$' ~/.ssh/config 2>/dev/null; then
	cat >>~/.ssh/config <<EOF
Host cxl-host cxl-device
    StrictHostKeyChecking accept-new
EOF
	chmod 600 ~/.ssh/config
fi
# mpiexec also ssh's to its own node by name when it is in --host
cat ~/.ssh/id_ed25519.pub >>~/.ssh/authorized_keys
sort -u -o ~/.ssh/authorized_keys ~/.ssh/authorized_keys

if ping -c 1 -W 2 "cxl-$PEER" >/dev/null 2>&1; then
	ssh-copy-id -i ~/.ssh/id_ed25519.pub "cxl-$PEER"
	ssh -o BatchMode=yes "cxl-$PEER" hostname
	log "Done: passwordless ssh to cxl-$PEER works"
else
	log "cxl-$PEER is not reachable yet. Run this script in the other" \
		"guest, then re-run it here to copy the ssh key."
fi
