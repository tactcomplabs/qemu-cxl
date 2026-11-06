#!/bin/bash
# Download, configure and build OSSS OpenSHMEM and its prerequisites
# (aside from custom UCX installation, which should already be present).
#
# Usage: ./build-osss.sh [--prefix=<prefix_dir>] [--debug] [--ucx=<ucx_dir>]
#   --prefix     prefix dir used for ALL `make install`
#   --debug      configure OSSS with debug enabled
#   --ucx        directory where ucx has been installed; defaults to $HOME/ucx/build
#   --skip-apt   skip apt update/upgrade, for repeated builds
#
#   If no prefix is provided, an 'install' directory will be created and installed
#   to in each repository accordingly. They must be installed to work properly and
#   the install location must be predictable for the prerequisites.

set -e
START_DIR=$HOME
UCX_DIR=$START_DIR/ucx
BUILD_DIR=$UCX_DIR/build
N_JOBS=4
UCX_DEF_INSTALL=$UCX_DIR/install-debug
SKIP_APT=0

# only a PMIX default dir for if prefix is not provided
PMIX_DIR=$HOME/openpmix
PMIX_INSTALL_DIR=$PMIX_DIR/install

OMPI_DIR=$HOME/openmpi-5.0.11
OMPI_INSTALL_DIR=$OMPI_DIR/install

OSSS_DIR=$HOME/osss-ucx
OSSS_INSTALL_DIR=$OSSS_DIR/install

PREFIX=""
UCX_INSTALL=""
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
  --skip-apt) SKIP_APT=1 ;;
  *)
    echo "Unknown argument: $arg" >&2
    usage
    ;;
  esac
done

# Download necessary apt packages, required for building prereqs
if ! [[ $SKIP_APT ]]; then
    sudo apt update
    sudo apt install --assume-yes flex autoconf automake libtool libevent-dev pkg-config libhwloc-dev   
fi

PMIX_CONFIGURE_ARGS=()
OMPI_CONFIGURE_ARGS=()
OSSS_CONFIGURE_ARGS=()
if [ -n "$PREFIX" ]; then
  # configure rejects relative prefixes
  mkdir -p "$PREFIX"
  PMIX_CONFIGURE_ARGS+=("--prefix=$PREFIX")
  OMPI_CONFIGURE_ARGS+=("--prefix=$PREFIX")
  OSSS_CONFIGURE_ARGS+=("--prefix=$PREFIX")
  # Prefix is used for both prereqs and OSSS, so if prefix is
  # set it is also used as pmix location for OMPI and OSSS
  OMPI_CONFIGURE_ARGS+=("--with-pmix=$PREFIX")
  OSSS_CONFIGURE_ARGS+=("--with-pmix=$PREFIX")
else
  # if no prefix, point to a default dir we create in each repo
  # want all programs to install
  PMIX_CONFIGURE_ARGS+=("--prefix=$PMIX_INSTALL_DIR")
  OMPI_CONFIGURE_ARGS+=("--prefix=$OMPI_INSTALL_DIR")
  OSSS_CONFIGURE_ARGS+=("--prefix=$OSSS_INSTALL_DIR")

  OMPI_CONFIGURE_ARGS+=("--with-pmix=$PMIX_INSTALL_DIR")
  OSSS_CONFIGURE_ARGS+=("--with-pmix=$PMIX_INSTALL_DIR")
fi

if [ -n "$UCX_INSTALL" ]; then
  OMPI_CONFIGURE_ARGS+=("--with-ucx=$UCX_INSTALL")
  OSSS_CONFIGURE_ARGS+=("--with-ucx=$UCX_INSTALL")
  if [ ! -d "$UCX_INSTALL" ]; then
    echo "UCX_INSTALL ($UCX_INSTALL) does not exist"
    exit 1
  fi
else
  OMPI_CONFIGURE_ARGS+=("--with-ucx=$UCX_DEF_INSTALL")
  OSSS_CONFIGURE_ARGS+=("--with-ucx=$UCX_DEF_INSTALL")
  if [ ! -d "$UCX_DEF_INSTALL" ]; then
    echo "UCX_DEF_INSTALL ($UCX_DEF_INSTALL) does not exist"
    exit 1
  fi
fi

cd $START_DIR

# Download and build PMIx
git clone --branch v5.0.11 --single-branch https://github.com/openpmix/openpmix.git && cd openpmix
git submodule update --init
if [ ! -n "$PREFIX" ]; then
  mkdir -p $PMIX_INSTALL_DIR
fi
./autogen.pl
./configure "${PMIX_CONFIGURE_ARGS[@]}"
make -j $N_JOBS
make install
cd $START_DIR

# Download and build Open MPI
wget https://download.open-mpi.org/release/open-mpi/v5.0/openmpi-5.0.11.tar.gz
gunzip openmpi-5.0.11.tar.gz
tar xf openmpi-5.0.11.tar
cd openmpi-5.0.11/
if [ ! -n "$PREFIX" ]; then
  mkdir -p $OMPI_INSTALL_DIR
fi
./configure "${OMPI_CONFIGURE_ARGS[@]}"
make -j $N_JOBS all
make install
cd $START_DIR

# Download and build OSSS OpenSHMEM
if [ "$DEBUG" -eq 1 ]; then
  OSSS_CONFIGURE_ARGS+=("--enable-debug")
fi
git clone https://github.com/openshmem-org/osss-ucx.git && cd osss-ucx
if [ ! -n "$PREFIX" ]; then
  mkdir -p $OSSS_INSTALL_DIR
fi
./autogen.sh
./configure "${OSSS_CONFIGURE_ARGS[@]}"
make -j $N_JOBS
make install
