#!/bin/bash
# Check out, configure and build the qemu and kernel submodules for the
# architecture of the current branch. Safe to re-run, e.g. after a git pull.
#
# Usage: ./prepare-host.sh [--debug] [--nprocs=<n>]
#   --debug   configure qemu to enable debugging
#   --nprocs  number of procs used to build qemu and kernel; default is 4
#
#   Submodules are moved to the commits this branch records, except for any that
#   has a local branch checked out: that one is built as it is.
#
#   Be warned that kernel compilation may last several hours, especially
#   with low proc count.

set -euo pipefail

REPO_ROOT=$(git rev-parse --show-toplevel)
source "$(dirname "${BASH_SOURCE[0]}")/arch-env.sh"
DEBUG=0
NPROCS=4

usage() {
  sed -n '5,7p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 1
}

for arg in "$@"; do
  case "$arg" in
  --debug) DEBUG=1 ;;
  --nprocs=*) NPROCS="${arg#--nprocs=}" ;;
  -h | --help) usage ;;
  *)
    echo "Unknown argument: $arg" >&2
    usage
    ;;
  esac
done

if ! [[ $NPROCS =~ ^[1-9][0-9]*$ ]]; then
  echo "--nprocs must be a positive integer" >&2
  exit 1
fi

# Report every missing package now, rather than one at a time during the builds
check_packages() {
  local pkg missing=()
  command -v dpkg-query >/dev/null || return 0
  for pkg in "${HOST_PACKAGES[@]}"; do
    if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q 'ok installed'; then
      missing+=("$pkg")
    fi
  done
  if [ ${#missing[@]} -gt 0 ]; then
    echo "Missing packages. Install them with:" >&2
    echo "  sudo apt install ${missing[*]}" >&2
    exit 1
  fi
}

# "git checkout" of another branch doesn't move the submodules, so do it here
sync_submodule() {
  local name=$1 path=$REPO_ROOT/$1 branch depth=()
  if [ ! -e "$path/.git" ]; then
    depth=(--depth 1)
  elif branch=$(git -C "$path" symbolic-ref -q --short HEAD); then
    if [ "$(git -C "$path" rev-parse HEAD)" != "$(git -C "$REPO_ROOT" rev-parse ":$name")" ]; then
      echo "NOTE: $name has branch '$branch' checked out, which is not at the commit" \
        "this repo records; leaving it alone" >&2
    fi
    return 0
  elif [ "$(git -C "$path" rev-parse --is-shallow-repository)" = true ]; then
    depth=(--depth 1)
  fi
  git -C "$REPO_ROOT" submodule update --init "${depth[@]}" -- "$name"
}

check_packages

# ucx is not needed on the host; the guests clone it themselves
for name in qemu kernel openshmem-npbs; do
  sync_submodule "$name"
done

# Build QEMU
QEMU_CONFIGURE_ARGS+=(--disable-docs)
if [ "$DEBUG" -eq 1 ]; then
  QEMU_CONFIGURE_ARGS+=(--enable-debug)
fi
mkdir -p "$QEMU_BUILD_DIR"
cd "$QEMU_BUILD_DIR"
../configure "${QEMU_CONFIGURE_ARGS[@]}"
make -j "$NPROCS"

# Build kernel
kernel_configure
make -C "$KERNEL_SRC" "${KERNEL_MAKE_ARGS[@]}" -j "$NPROCS" "${KERNEL_TARGETS[@]}"

echo "Done. Next: scripts/host/build-images.sh (see README)"
