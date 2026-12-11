#!/bin/bash
# Configure, build and install OpenUCX out-of-tree in ucx/build.
#
# Usage: ./build-openucx.sh [--prefix=<prefix_dir>] [--debug]
#   --prefix  prefix dir for `make install` (default: $HOME/ucx/install, from
#             guest-env.sh; a --debug build installs there too)
#   --debug   configure with contrib/configure-devel and wrap make in `bear`
#             to generate compile_commands.json

set -e
source "$(dirname "${BASH_SOURCE[0]}")/guest-env.sh"
START_DIR=$HOME
UCX_DIR=$START_DIR/ucx
BUILD_DIR=$UCX_DIR/build
N_JOBS=4

PREFIX=$GUEST_UCX_PREFIX
DEBUG=0

usage() {
  echo "Usage: $0 [--prefix=<prefix_dir>] [--debug]" >&2
  exit 1
}

for arg in "$@"; do
  case "$arg" in
  --prefix=*) PREFIX="${arg#--prefix=}" ;;
  --debug) DEBUG=1 ;;
  -h | --help) usage ;;
  *)
    echo "Unknown argument: $arg" >&2
    usage
    ;;
  esac
done

if [ "$DEBUG" -eq 1 ] && ! command -v bear >/dev/null; then
  echo "--debug requires 'bear' to be installed" >&2
  exit 1
fi

# Removed conditional autogen execution; if build fails due to missing
# dependencies/packages, failing to rerun autogen will cause configure/make
# to fail incorrectly
cd "$UCX_DIR" && ./autogen.sh

# --enable-mt: OpenSHMEM's progress thread shares the UCP worker with the
# PE's main thread, which needs UCX's thread-safe build
# configure rejects relative prefixes
mkdir -p "$PREFIX"
CONFIGURE_ARGS=(--with-cxl --enable-mt "--prefix=$(cd "$PREFIX" && pwd)")

if [ "$DEBUG" -eq 1 ]; then
  CONFIGURE=$UCX_DIR/contrib/configure-devel
else
  CONFIGURE=$UCX_DIR/contrib/configure-release
fi

mkdir -p "$BUILD_DIR"
cd "$BUILD_DIR"

# configure-devel/release locate ../configure relative to themselves,
# so they work fine when invoked from the build directory
"$CONFIGURE" "${CONFIGURE_ARGS[@]}"

if [ "$DEBUG" -eq 1 ]; then
  bear --output "$BUILD_DIR/compile_commands.json" -- make -j "$N_JOBS"
else
  make -j "$N_JOBS"
fi

make install
