#!/bin/bash
# Build the OpenSHMEM NAS Parallel Benchmarks (openshmem-org/openshmem-npbs)
# and the cxl OpenSHMEM test against OSSS OpenSHMEM. Run inside both guests,
# after build-openshmem.sh, with the same paths in each: mpiexec starts the
# same binary path on both.
#
# Needs this repo's naspb/shmem copied to the guest, by default to ~/shmem:
#   scp -r naspb/shmem $USER@cxl-host:~
#
# Usage: ./build-npb.sh [--prefix=<dir>] [--shmem-src=<dir>] [--src=<dir>]
#                       [--classes=<S,W,...>] [--nprocs=<n>]
#   --prefix     OSSS install prefix (default: $HOME/openshmem)
#   --shmem-src  copy of naspb/shmem (default: $HOME/shmem)
#   --src        where openshmem-npbs is cloned (default: $HOME)
#   --classes    comma-separated problem classes (default: S)
#   --nprocs     PE count to build for (default: 4). IS and MG need a
#                power of two, BT and SP a perfect square; each is skipped
#                otherwise. EP runs on any count.
#
# Binaries land in <src>/openshmem-npbs/{C,Fortran}/bin/<bench>.<class>.<n>.

set -euo pipefail

# Commit the plan in docs/openshmem_npb.md was checked against
NPB_COMMIT=0028e8d

PREFIX=$HOME/openshmem
SHMEM_SRC=$HOME/shmem
SRC_DIR=$HOME
CLASSES=S
NPROCS=4

usage() {
	sed -n '10,18p' "$0" | sed 's/^# \{0,1\}//' >&2
	exit 1
}

for arg in "$@"; do
	case "$arg" in
	--prefix=*) PREFIX="${arg#--prefix=}" ;;
	--shmem-src=*) SHMEM_SRC="${arg#--shmem-src=}" ;;
	--src=*) SRC_DIR="${arg#--src=}" ;;
	--classes=*) CLASSES="${arg#--classes=}" ;;
	--nprocs=*) NPROCS="${arg#--nprocs=}" ;;
	-h | --help) usage ;;
	*)
		echo "Unknown argument: $arg" >&2
		usage
		;;
	esac
done

for f in "$PREFIX/bin/oshcc" "$SHMEM_SRC/fshmem/fshmem.c" \
	"$SHMEM_SRC/npb/make.def"; do
	if [ ! -e "$f" ]; then
		echo "Missing $f; check --prefix and --shmem-src" >&2
		exit 1
	fi
done
if ! command -v gfortran >/dev/null; then
	echo "gfortran not found (build-openshmem.sh installs it)" >&2
	exit 1
fi

SHMEM_SRC=$(cd "$SHMEM_SRC" && pwd)
mkdir -p "$SRC_DIR"
SRC_DIR=$(cd "$SRC_DIR" && pwd)
export PATH=$PREFIX/bin:$PATH

log() { echo -e "\n==> $*"; }

is_pow2() { [ "$1" -gt 0 ] && [ $(($1 & ($1 - 1))) -eq 0 ]; }
is_square() {
	local r
	r=$(awk -v n="$1" 'BEGIN { printf "%d", sqrt(n) + 0.5 }')
	[ $((r * r)) -eq "$1" ]
}

# --- Fortran shim and cxl test ------------------------------------------------
log "Building the Fortran SHMEM shim"
make -C "$SHMEM_SRC/fshmem"

# log "Building shmem_cxl_rma"
# oshcc -O2 -g -Wall -fno-pie -no-pie -o "$SHMEM_SRC/shmem_cxl_rma" \
# 	"$SHMEM_SRC/shmem_cxl_rma.c"

# --- NAS Parallel Benchmarks --------------------------------------------------
NPB_SRC=$SRC_DIR/openshmem-npbs
if [ ! -d "$NPB_SRC" ]; then
	log "Cloning openshmem-npbs"
	git clone https://github.com/openshmem-org/openshmem-npbs.git "$NPB_SRC"
	git -C "$NPB_SRC" checkout -q "$NPB_COMMIT"
fi

for lang in C Fortran; do
	sed "s|@FSHMEM_DIR@|$SHMEM_SRC/fshmem|" "$SHMEM_SRC/npb/make.def" \
		>"$NPB_SRC/$lang/config/make.def"
done

BUILT=()
build() { # <C|Fortran> <BENCH> <class> <nprocs>
	local bin
	bin=$NPB_SRC/$1/bin/$(echo "$2" | tr '[:upper:]' '[:lower:]').$3.$4
	log "Building $2 class $3 for $4 PEs"
	make -C "$NPB_SRC/$1" "$2" CLASS="$3" NPROCS="$4"
	# Static symmetric data must be at the same address on every PE
	if ! readelf -h "$bin" | grep -q 'Type:.*EXEC'; then
		echo "$bin is position independent; check make.def" >&2
		exit 1
	fi
	BUILT+=("$bin")
}

IFS=, read -ra CLASS_LIST <<<"$CLASSES"
for class in "${CLASS_LIST[@]}"; do
	if is_pow2 "$NPROCS"; then
		build C IS "$class" "$NPROCS"
		build Fortran MG "$class" "$NPROCS"
	else
		log "Skipping IS and MG: $NPROCS PEs is not a power of two"
	fi
	build Fortran EP "$class" "$NPROCS"
	if is_square "$NPROCS"; then
		build Fortran BT "$class" "$NPROCS"
		build Fortran SP "$class" "$NPROCS"
	else
		log "Skipping BT and SP: $NPROCS PEs is not a square"
	fi
done

log "Done. Built:"
# printf '  %s\n' "$SHMEM_SRC/shmem_cxl_rma" "${BUILT[@]}"
