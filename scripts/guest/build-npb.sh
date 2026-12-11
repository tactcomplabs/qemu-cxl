#!/bin/bash
# Build the OpenSHMEM NAS Parallel Benchmarks (this repo's openshmem-npbs
# submodule, which includes the Fortran SHMEM shim) against OSSS OpenSHMEM.
# Optionally also builds the shmem_cxl_rma test. Run inside both guests,
# after build-osss.sh, with the same paths in each: mpiexec starts the same
# binary path on both.
#
# Copy the submodule to each guest first (from the top of this repo):
#   rsync -a --exclude .git openshmem-npbs $USER@cxl-host:~
#
# Usage: ./build-npb.sh [--prefix=<dir>] [--src=<dir>] [--benchmarks=<list>]
#                       [--classes=<S,W,...>] [--nprocs=<n>] [--cxl-test=<file>]
#   --prefix      OSSS install prefix (default: $HOME/.local, from
#                 guest-env.sh). Its oshcc is used even if another one comes
#                 first on PATH: the distro's /usr/bin/oshcc is Open MPI's,
#                 which ignores OSH_CC and can't link Fortran.
#   --src         copy of openshmem-npbs (default: $HOME/openshmem-npbs)
#   --benchmarks  comma-separated (default: IS,EP,MG,BT,SP,CG,FT,LU,DT).
#                 DT builds for class S only.
#   --classes     comma-separated problem classes (default: S)
#   --nprocs      PE count to build for (default: 4). IS, MG, CG, FT and LU
#                 need a power of two, BT and SP a perfect square; each is
#                 skipped otherwise. EP and DT build for any count.
#   --cxl-test    also build this shmem_cxl_rma.c, next to it without the .c
#
# Binaries land in <src>/{C,Fortran}/bin/<bench>.<class>.<n> (DT: dt.<class>.x).

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/guest-env.sh"

PREFIX=$GUEST_OSSS_PREFIX
NPB_SRC=$GUEST_NPB_SRC
BENCHMARKS=IS,EP,MG,BT,SP,CG,FT,LU,DT
CLASSES=S
NPROCS=4
CXL_TEST=

usage() {
	sed -n '11,26p' "$0" | sed 's/^# \{0,1\}//' >&2
	exit 1
}

for arg in "$@"; do
	case "$arg" in
	--prefix=*) PREFIX="${arg#--prefix=}" ;;
	--src=*) NPB_SRC="${arg#--src=}" ;;
	--benchmarks=*) BENCHMARKS="${arg#--benchmarks=}" ;;
	--classes=*) CLASSES="${arg#--classes=}" ;;
	--nprocs=*) NPROCS="${arg#--nprocs=}" ;;
	--cxl-test=*) CXL_TEST="${arg#--cxl-test=}" ;;
	-h | --help) usage ;;
	*)
		echo "Unknown argument: $arg" >&2
		usage
		;;
	esac
done

if [ ! -x "$PREFIX/bin/oshcc" ]; then
	echo "No oshcc in $PREFIX/bin; run build-osss.sh or pass --prefix" >&2
	exit 1
fi
export PATH=$PREFIX/bin:$PATH
if ! command -v gfortran >/dev/null; then
	echo "gfortran not found (sudo apt install gfortran)" >&2
	exit 1
fi
for f in "$NPB_SRC/fshmem/fshmem.c" "$NPB_SRC/config/make.def" \
	${CXL_TEST:+"$CXL_TEST"}; do
	if [ ! -e "$f" ]; then
		echo "Missing $f; check --src and --cxl-test" >&2
		exit 1
	fi
done
NPB_SRC=$(cd "$NPB_SRC" && pwd)

log() { echo -e "\n==> $*"; }

is_pow2() { [ "$1" -gt 0 ] && [ $(($1 & ($1 - 1))) -eq 0 ]; }
is_square() {
	local r
	r=$(awk -v n="$1" 'BEGIN { printf "%d", sqrt(n) + 0.5 }')
	[ $((r * r)) -eq "$1" ]
}

# --- Fortran shim and cxl test ------------------------------------------------
log "Building the Fortran SHMEM shim"
make -C "$NPB_SRC/fshmem"

BUILT=()
if [ -n "$CXL_TEST" ]; then
	log "Building shmem_cxl_rma"
	oshcc -O2 -g -Wall -fno-pie -no-pie -o "${CXL_TEST%.c}" "$CXL_TEST"
	BUILT+=("${CXL_TEST%.c}")
fi

# --- NAS Parallel Benchmarks --------------------------------------------------
build() { # <C|Fortran> <BENCH> <class> <nprocs>
	local bin name
	name=$(echo "$2" | tr '[:upper:]' '[:lower:]')
	if [ ! -d "$NPB_SRC/$1/$2" ]; then
		echo "$2 is not in $NPB_SRC/$1 (not ported yet?)" >&2
		exit 1
	fi
	if [ "$2" = DT ]; then
		bin=$NPB_SRC/$1/bin/$name.$3.x
	else
		bin=$NPB_SRC/$1/bin/$name.$3.$4
	fi
	log "Building $2 class $3 for $4 PEs"
	make -C "$NPB_SRC/$1" "$2" CLASS="$3" NPROCS="$4"
	# Static symmetric data must be at the same address on every PE
	if ! readelf -h "$bin" | grep -q 'Type:.*EXEC'; then
		echo "$bin is position independent; check config/make.def" >&2
		exit 1
	fi
	BUILT+=("$bin")
}

IFS=, read -ra BENCH_LIST <<<"$BENCHMARKS"
IFS=, read -ra CLASS_LIST <<<"$CLASSES"
for class in "${CLASS_LIST[@]}"; do
	for bench in "${BENCH_LIST[@]}"; do
		bench=$(echo "$bench" | tr '[:lower:]' '[:upper:]')
		case "$bench" in
		IS) lang=C ;;
        DT) lang=C 
            if [[ "$class" != "S" ]]; then
                log "Skipping DT class $class: DT only supports class S"
                continue
            fi
        ;;
		EP | MG | BT | SP | CG | FT | LU) lang=Fortran ;;
		*)
			echo "Unknown benchmark: $bench" >&2
			exit 1
			;;
		esac
		case "$bench" in
		IS | MG | CG | FT | LU)
			if ! is_pow2 "$NPROCS"; then
				log "Skipping $bench: $NPROCS PEs is not a power of two"
				continue
			fi
			;;
		BT | SP)
			if ! is_square "$NPROCS"; then
				log "Skipping $bench: $NPROCS PEs is not a square"
				continue
			fi
			;;
		esac
		build "$lang" "$bench" "$class" "$NPROCS"
	done
done

log "Done. Built:"
if [ ${#BUILT[@]} -gt 0 ]; then
	printf '  %s\n' "${BUILT[@]}"
fi
