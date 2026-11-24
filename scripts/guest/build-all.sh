#!/bin/bash
# Build UCX, OSSS OpenSHMEM (and its prerequisites) and the NAS Parallel
# Benchmarks on a guest. Requires qemu-cxl/scripts/guest to be copied to the
# guest (where this script is run from), and the openshmem-npbs submodule
# copied to it, from the top of the repo on the host:
#   rsync -a --exclude .git openshmem-npbs $USER@cxl-host:~
# It also requires several packages:
# sudo apt install gcc g++ gfortran make autoconf libtool bear flex autoconf \
#                  automake libtool libevent-dev pkg-config libhwloc-dev zlib1g-dev
#
# Usage: ./build-all.sh [--ucx=<dir>] [--osss=<dir>] [--src=<dir>]
#                       [--classes=<S,W,...>] [--nprocs=<n>]
#                       [--cxl-test=<file>] [--debug]
#   --ucx        UCX install prefix (default: $HOME/ucx/install-release)
#   --osss       OSSS (and prereqs) install prefix (default: $HOME/.local)
#   --src        copy of the openshmem-npbs submodule
#                (default: $HOME/openshmem-npbs)
#   --classes    comma-separated NPB problem classes (default: S)
#   --nprocs     PE count to build NPB for (default: 4). IS and MG need a
#                power of two, BT and SP a perfect square; each is skipped
#                otherwise. EP runs on any count.
#   --cxl-test   also build this shmem_cxl_rma.c (from tests/shmem/)
#   --debug      Configures UCX/OSSS for debugging
#
# NPB binaries land in <src>/{C,Fortran}/bin/<bench>.<class>.<n>.
# After, users should prepare for NPB execution with setup-cxl-perms.sh and
# setup-shmem-net.sh (see README).

set -e

# Default install locations and parameters
SCRIPT_DIR=$HOME/guest               # where guest scripts were copied from host
UCX_PREFIX=$HOME/ucx/install-release # ucx install dir
OSSS_PREFIX=$HOME/.local             # osss-ucx install dir
NPB_SRC=$HOME/openshmem-npbs         # where the submodule was copied from host
NPB_CLASSES=S
NPB_PROCS=4
CXL_TEST=
DEBUG=0

usage() {
  sed -n '11,23p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 1
}

for arg in "$@"; do
  case "$arg" in
  --ucx=*) UCX_PREFIX="${arg#--ucx=}" ;;
  --osss=*) OSSS_PREFIX="${arg#--osss=}" ;;
  --src=*) NPB_SRC="${arg#--src=}" ;;
  --classes=*) NPB_CLASSES="${arg#--classes=}" ;;
  --nprocs=*) NPB_PROCS="${arg#--nprocs=}" ;;
  --cxl-test=*) CXL_TEST="${arg#--cxl-test=}" ;;
  --debug) DEBUG=1 ;;
  -h | --help) usage ;;
  *)
    echo "Unknown argument: $arg" >&2
    usage
    ;;
  esac
done

# Check the copied inputs now rather than after the UCX and OSSS builds
if [ ! -e "$NPB_SRC/fshmem/fshmem.c" ]; then
  echo "No openshmem-npbs copy at $NPB_SRC; copy the submodule from the host" >&2
  echo "(rsync -a --exclude .git openshmem-npbs \$USER@<guest>:~) or pass --src" >&2
  exit 1
fi
if [ -n "$CXL_TEST" ] && [ ! -e "$CXL_TEST" ]; then
  echo "Missing $CXL_TEST" >&2
  exit 1
fi

UCX_ARGS=()
OSSS_ARGS=()
NPB_ARGS=()

UCX_ARGS+=("--prefix=$UCX_PREFIX")

OSSS_ARGS+=("--prefix=$OSSS_PREFIX")
OSSS_ARGS+=("--ucx=$UCX_PREFIX")

NPB_ARGS+=("--prefix=$OSSS_PREFIX")
NPB_ARGS+=("--src=$NPB_SRC")
NPB_ARGS+=("--classes=$NPB_CLASSES")
NPB_ARGS+=("--nprocs=$NPB_PROCS")
if [ -n "$CXL_TEST" ]; then
  NPB_ARGS+=("--cxl-test=$CXL_TEST")
fi

if [ "$DEBUG" -eq 1 ]; then
  UCX_ARGS+=("--debug")
  OSSS_ARGS+=("--debug")
fi

# build-openucx.sh builds from $HOME/ucx
if [ ! -d "$HOME/ucx" ]; then
  git clone https://github.com/tactcomplabs/ucx-cxl.git "$HOME/ucx"
fi
$SCRIPT_DIR/build-openucx.sh \
  "${UCX_ARGS[@]}"

$SCRIPT_DIR/build-osss.sh \
  "${OSSS_ARGS[@]}"

$SCRIPT_DIR/build-npb.sh \
  "${NPB_ARGS[@]}"
