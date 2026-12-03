#!/bin/bash
# Download, configure and build OSSS OpenSHMEM and its prerequisites
# (aside from custom UCX installation, which should already be present).
#
# Usage: ./build-osss.sh [--prefix=<prefix_dir>] [--debug] [--ucx=<ucx_dir>]
#   --prefix     prefix for ALL `make install`s: PMIx, Open MPI and OSSS
#                (default: $HOME/.local, from guest-env.sh). They share one
#                prefix because run-shmem.sh takes mpiexec and OSSS from it.
#   --debug      configure OSSS with debug enabled
#   --ucx        UCX install prefix (default: $HOME/ucx/install, from
#                guest-env.sh)

set -e
source "$(dirname "${BASH_SOURCE[0]}")/guest-env.sh"
START_DIR=$HOME
N_JOBS=4

PREFIX=$GUEST_OSSS_PREFIX
UCX_INSTALL=$GUEST_UCX_PREFIX
DEBUG=0

usage() {
  echo "Usage: $0 [--prefix=<prefix_dir>] [--debug] [--ucx=<ucx_dir>]" >&2
  exit 1
}

for arg in "$@"; do
  case "$arg" in
  --prefix=*) PREFIX="${arg#--prefix=}" ;;
  --debug) DEBUG=1 ;;
  --ucx=*) UCX_INSTALL="${arg#--ucx=}" ;;
  -h | --help) usage ;;
  *)
    echo "Unknown argument: $arg" >&2
    usage
    ;;
  esac
done

if [ ! -d "$UCX_INSTALL" ]; then
  echo "UCX install $UCX_INSTALL does not exist; run build-openucx.sh or pass --ucx" >&2
  exit 1
fi

# configure rejects relative prefixes
mkdir -p "$PREFIX"
PREFIX=$(cd "$PREFIX" && pwd)
# PMIx is installed to the same prefix, so OMPI and OSSS find it there
PMIX_CONFIGURE_ARGS=("--prefix=$PREFIX")
OMPI_CONFIGURE_ARGS=("--prefix=$PREFIX" "--with-pmix=$PREFIX" "--with-ucx=$UCX_INSTALL")
OSSS_CONFIGURE_ARGS=("--prefix=$PREFIX" "--with-pmix=$PREFIX" "--with-ucx=$UCX_INSTALL")

cd $START_DIR

# Each source tree is fetched only if missing, so a rerun (e.g. with a new
# --ucx or --prefix) reconfigures, rebuilds and reinstalls the existing trees.

# Download and build PMIx
if [ ! -d openpmix ]; then
  git clone --branch v5.0.11 --single-branch https://github.com/openpmix/openpmix.git
fi
cd openpmix
git submodule update --init
./autogen.pl
./configure "${PMIX_CONFIGURE_ARGS[@]}"
make -j $N_JOBS
make install
cd $START_DIR

# Download and build Open MPI
if [ ! -d openmpi-5.0.11 ]; then
  wget https://download.open-mpi.org/release/open-mpi/v5.0/openmpi-5.0.11.tar.gz
  tar xzf openmpi-5.0.11.tar.gz
  rm openmpi-5.0.11.tar.gz
fi
cd openmpi-5.0.11/
./configure "${OMPI_CONFIGURE_ARGS[@]}"
make -j $N_JOBS all
make install
cd $START_DIR

# Download and build OSSS OpenSHMEM
if [ "$DEBUG" -eq 1 ]; then
  OSSS_CONFIGURE_ARGS+=("--enable-debug")
fi
if [ ! -d osss-ucx ]; then
  git clone https://github.com/openshmem-org/osss-ucx.git
fi
cd osss-ucx
./autogen.sh
./configure "${OSSS_CONFIGURE_ARGS[@]}"
# A rerun may point at a different UCX; make sure everything is relinked
if [ -f Makefile ]; then
  make clean
fi
make -j $N_JOBS
make install
