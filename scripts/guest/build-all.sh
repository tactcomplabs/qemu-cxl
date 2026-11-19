#!/bin/bash
# This script requires qemu-cxl/scripts/guest to be copied to the guest
# (where this script is ran from). It also requires several packages:
# sudo apt install gcc g++ gfortran make autoconf libtool bear flex autoconf \
#                  automake libtool libevent-dev pkg-config libhwloc-dev zlib1g-dev
#
# Usage: ./build-all.sh [--ucx=<dir>] [--osss=<dir>] [--shim=<dir>]
#                       [--patch=<dir>] [--classes=<S,W,...>]
#                       [--nprocs=<n>] [--debug]
#   --ucx        UCX install prefix (default: $HOME/ucx/install-release)
#   --osss       OSSS (and prereqs) install prefix (default: $HOME/.local)
#   --shim       Copy of naspb/shmem location (default: $HOME/shmem)
#   --patch      File path of naspb patch file (default: $HOME/changes.patch)
#   --classes    comma-separated NPB problem classes (default: S)
#   --nprocs     PE count to build NPB for (default: 4). IS and MG need a
#                power of two, BT and SP a perfect square; each is skipped
#                otherwise. EP runs on any count.
#   --debug      Configures UCX/OSSS for debugging
#
# NPB binaries land in $HOME/openshmem-npbs/{C,Fortran}/bin/<bench>.<class>.<n>.
# After, users should prepare for NPB execution with setup-cxl-perms.sh and
# setup-shmem-net.sh (see README).

set -e

# Default install locations and parameters
SCRIPT_DIR=$HOME/guest               # where guest scripts were copied from host
UCX_PREFIX=$HOME/ucx/install-release # ucx install dir
OSSS_PREFIX=$HOME/.local             # osss-ucx install dir
SHMEM_SHIM=$HOME/shmem               # where naspb/shmem was copied from host
OSHMEM_DIR=$HOME                     # where openshmem-npbs is cloned
NPB_CLASSES=S
NPB_PROCS=4
PATCH_FILE=$HOME/changes.patch # where naspb patch file is
DEBUG=0

usage() {
  sed -n '7,18p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 1
}

for arg in "$@"; do
  case "$arg" in
  --ucx=*) UCX_PREFIX="${arg#--ucx=}" ;;
  --osss=*) OSSS_PREFIX="${arg#--osss=}" ;;
  --shim=*) SHMEM_SHIM="${arg#--shim=}" ;;
  --patch=*) PATCH_FILE="${arg#--patch=}" ;;
  --classes=*) NPB_CLASSES="${arg#--classes=}" ;;
  --nprocs=*) NPB_PROCS="${arg#--nprocs=}" ;;
  --debug) DEBUG=1 ;;
  -h | --help) usage ;;
  *)
    echo "Unknown argument: $arg" >&2
    usage
    ;;
  esac
done

UCX_ARGS=()
OSSS_ARGS=()
NPB_ARGS=()

UCX_ARGS+=("--prefix=$UCX_PREFIX")

OSSS_ARGS+=("--prefix=$OSSS_PREFIX")
OSSS_ARGS+=("--ucx=$UCX_PREFIX")

NPB_ARGS+=("--prefix=$OSSS_PREFIX")
NPB_ARGS+=("--shmem-src=$SHMEM_SHIM")
NPB_ARGS+=("--src=$OSHMEM_DIR")
NPB_ARGS+=("--classes=$NPB_CLASSES")
NPB_ARGS+=("--nprocs=$NPB_PROCS")

if [ "$DEBUG" -eq 1 ]; then
  UCX_ARGS+=("--debug")
  OSSS_ARGS+=("--debug")
fi

git clone https://github.com/tactcomplabs/ucx-cxl.git ucx
$SCRIPT_DIR/build-openucx.sh \
  "${UCX_ARGS[@]}"

$SCRIPT_DIR/build-osss.sh \
  "${OSSS_ARGS[@]}"

git clone https://github.com/openshmem-org/openshmem-npbs.git && cd openshmem-npbs
git apply $PATCH_FILE && cd
$SCRIPT_DIR/build-npb.sh \
  "${NPB_ARGS[@]}"
