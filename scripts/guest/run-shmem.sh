#!/bin/bash
# Launch an OpenSHMEM program on both guests with all inter-guest traffic on
# the UCX cxl transport. Run inside the cxl-host guest, after
# setup-shmem-net.sh, build-osss.sh and build-npb.sh in both guests.
#
# Usage: ./run-shmem.sh [--np=<n>] [--prefix=<dir>] [--ucx=<dir>] <program> [args...]
#   --np      total PEs (default: 4); PEs 0..ceil(n/2)-1 run on cxl-host and
#             the rest on cxl-device. At most UCX_CXL_SLOTS (default 4) per
#             guest.
#   --prefix  OSSS/Open MPI install prefix (default: $HOME/.local, from
#             guest-env.sh)
#   --ucx     UCX install prefix (default: $HOME/ucx/install, from
#             guest-env.sh)
# <program> must exist at the same absolute path on both guests.
#
# Any UCX_* or SHMEM_* variables set in the environment are passed to every
# PE and override the defaults below, e.g.
#   UCX_PROTO_INFO=y ./run-shmem.sh ~/shmem_cxl_rma

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/guest-env.sh"

NP=4
PREFIX=$GUEST_OSSS_PREFIX
UCX_PREFIX=$GUEST_UCX_PREFIX
SUBNET=192.168.100.0/24
LINK_STATE=/sys/class/misc/cxl_accel0/device/link_state

usage() {
	sed -n '6,15p' "$0" | sed 's/^# \{0,1\}//' >&2
	exit 1
}

while [ $# -gt 0 ]; do
	case "$1" in
	--np=*) NP="${1#--np=}" ;;
	--prefix=*) PREFIX="${1#--prefix=}" ;;
	--ucx=*) UCX_PREFIX="${1#--ucx=}" ;;
	-h | --help) usage ;;
	--) shift; break ;;
	-*)
		echo "Unknown argument: $1" >&2
		usage
		;;
	*) break ;;
	esac
	shift
done
[ $# -ge 1 ] || usage

PROGRAM=$(realpath "$1")
shift
if [ ! -x "$PROGRAM" ]; then
	echo "$PROGRAM is not an executable" >&2
	exit 1
fi
if [ "$NP" -lt 2 ]; then
	echo "--np must be at least 2, so that PEs run on both guests" >&2
	exit 1
fi

HOST_PES=$(((NP + 1) / 2))
DEVICE_PES=$((NP - HOST_PES))
if [ "$HOST_PES" -gt "${UCX_CXL_SLOTS:-4}" ]; then
	echo "$HOST_PES PEs per guest exceeds UCX_CXL_SLOTS=${UCX_CXL_SLOTS:-4}" >&2
	exit 1
fi

# Before the device handshake, aperture reads silently return garbage
for where in local cxl-device; do
	if [ "$where" = local ]; then
		state=$(cat "$LINK_STATE" 2>/dev/null || echo missing)
	else
		state=$(ssh -o BatchMode=yes cxl-device cat "$LINK_STATE" 2>/dev/null ||
			echo unreachable)
	fi
	if [ "$state" != ready ]; then
		echo "CXL link on $where is '$state', not 'ready'" >&2
		exit 1
	fi
done

# Defaults; the caller's environment wins
: "${UCX_TLS:=cxl,posix,sysv,self}" # cross-guest PEs over cxl, same-guest over posix
: "${UCX_ALLOC_PRIO:=md:cxl}" # symmetric heap in the cxl memdev
: "${SHMEM_SYMMETRIC_SIZE:=32M}" # well under a 64 MB memdev slot
# Emulated RMA/AMO over cxl needs every PE to make progress while it waits
: "${SHMEM_PROGRESS_THREADS:=0-$((NP - 1))}"
export UCX_TLS UCX_ALLOC_PRIO SHMEM_SYMMETRIC_SIZE SHMEM_PROGRESS_THREADS
# UCX first: a stale UCX installed under $PREFIX (e.g. ~/.local) must not win
export LD_LIBRARY_PATH=$UCX_PREFIX/lib:$PREFIX/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
export PATH=$PREFIX/bin:$PATH

ENV_ARGS=(-x LD_LIBRARY_PATH -x PATH)
for var in $(compgen -e | grep -E '^(UCX|SHMEM)_'); do
	ENV_ARGS+=(-x "$var")
done

# mpiexec pins each PE to a core, and refuses to start more PEs than cores
BIND_ARGS=()
if [ "$HOST_PES" -gt "$(nproc)" ]; then
	BIND_ARGS=(--bind-to none)
fi

set -x
time mpiexec --prefix "$PREFIX" "${BIND_ARGS[@]}" \
	--host "cxl-host:$HOST_PES,cxl-device:$DEVICE_PES" -np "$NP" \
	--prtemca oob_tcp_if_include "$SUBNET" \
	"${ENV_ARGS[@]}" "$PROGRAM" "$@"
