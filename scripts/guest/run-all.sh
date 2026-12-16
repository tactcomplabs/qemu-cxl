#!/bin/bash
# Run the OpenSHMEM NAS Parallel Benchmarks one after another across both
# guests with run-shmem.sh, and print a table of each one's status and wall
# clock time. Run inside the cxl-host guest, after build-npb.sh in both guests.
#
# Usage: ./run-all.sh [--np=<n>] [--class=<c>] [--benchmarks=<list>]
#                     [--src=<dir>] [--logs=<dir>] [--prefix=<dir>] [--ucx=<dir>]
#   --np          total PEs (default: 4), as for run-shmem.sh. Picks the
#                 binaries <bench>.<class>.<n>, which build-npb.sh must have
#                 built with --nprocs=<n>.
#   --class       problem class (default: S)
#   --benchmarks  comma-separated (default: IS,EP,MG,BT,SP,CG,FT,LU,DT)
#   --src         copy of openshmem-npbs (default: $HOME/openshmem-npbs)
#   --logs        directory for each run's full output (default: a new
#                 directory under ${TMPDIR:-/tmp})
#   --prefix, --ucx   passed on to run-shmem.sh
#
# A run is SUCCESSFUL if mpiexec exits 0 and the benchmark prints
# "Verification = SUCCESSFUL"; otherwise FAILED. A benchmark is SKIPPED when
# --np doesn't suit it (IS, MG, CG, FT, LU need a power of two, BT and SP a
# perfect square), when its binary is missing in either guest, or when it
# can't fit the memdev slots.
#
# DT has one binary per class for any PE count, but needs one PE per node of
# its graph, so it runs the BH, WH and SH graphs as three rows, each with
# max(--np, nodes) PEs and as many UCX_CXL_SLOTS as that needs (at most 16).
# More slots need a bigger memdev (start-*.sh --cxl-mem-size) to fit the heap.
# Exit status is nonzero if any run FAILED.

set -uo pipefail
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/guest-env.sh"

NP=4
CLASS=S
BENCHMARKS=IS,EP,MG,BT,SP,CG,FT,LU,DT
NPB_SRC=$GUEST_NPB_SRC
LOGS=
PASSTHRU=()
MAX_SLOTS=16 # UCT_CXL_MAX_SLOTS
SLOT_OVERHEAD=270400 # UCT_CXL_RMA_OFFSET: bytes of a slot that aren't RMA region

usage() {
	sed -n '6,16p' "$0" | sed 's/^# \{0,1\}//' >&2
	exit 1
}

for arg in "$@"; do
	case "$arg" in
	--np=*) NP="${arg#--np=}" ;;
	--class=*) CLASS="${arg#--class=}" ;;
	--benchmarks=*) BENCHMARKS="${arg#--benchmarks=}" ;;
	--src=*) NPB_SRC="${arg#--src=}" ;;
	--logs=*) LOGS="${arg#--logs=}" ;;
	--prefix=* | --ucx=*) PASSTHRU+=("$arg") ;;
	-h | --help) usage ;;
	*)
		echo "Unknown argument: $arg" >&2
		usage
		;;
	esac
done

if ! [[ $NP =~ ^[0-9]+$ ]] || [ "$NP" -lt 2 ]; then
	echo "--np must be an integer of at least 2" >&2
	exit 1
fi
CLASS=$(echo "$CLASS" | tr '[:lower:]' '[:upper:]')
NPB_SRC=$(cd "$NPB_SRC" 2>/dev/null && pwd) || {
	echo "No openshmem-npbs at the --src path" >&2
	exit 1
}
if [ -z "$LOGS" ]; then
	LOGS=$(mktemp -d "${TMPDIR:-/tmp}/run-all.XXXXXX")
else
	mkdir -p "$LOGS"
fi

is_pow2() { [ "$1" -gt 0 ] && [ $(($1 & ($1 - 1))) -eq 0 ]; }
is_square() {
	local r
	r=$(awk -v n="$1" 'BEGIN { printf "%d", sqrt(n) + 0.5 }')
	[ $((r * r)) -eq "$1" ]
}

# Graph nodes of DT (BH and WH are the same size, SH is bigger), per class
dt_nodes() { # <class> <BH|WH|SH>
	case "$1/$2" in
	S/BH | S/WH) echo 5 ;;
	S/SH) echo 12 ;;
	W/BH | W/WH) echo 11 ;;
	W/SH) echo 32 ;;
	A/BH | A/WH) echo 21 ;;
	A/SH) echo 80 ;;
	B/BH | B/WH) echo 43 ;;
	B/SH) echo 192 ;;
	esac
}

to_bytes() { # <size in UCX or SHMEM syntax, e.g. 32M or 1gb>
	local s=${1^^}
	numfmt --from=iec "${s%B}" 2>/dev/null
}

# Does the symmetric heap fit the RMA region of a slot, with this many slots?
# Same memdev size as UCX uses: configured, else from the driver, else 256M.
heap_fits() { # <slots>
	local mem=${UCX_CXL_APERTURE_SIZE:-auto} heap
	if [ "${mem,,}" = auto ]; then
		mem=$(cat /sys/class/misc/cxl_accel_local0/size 2>/dev/null ||
			echo 256M)
	fi
	# Leave sizes we can't parse for UCX and OSSS to judge
	mem=$(to_bytes "$mem") || return 0
	heap=$(to_bytes "${SHMEM_SYMMETRIC_SIZE:-32M}") || return 0
	[ "$heap" -le $((mem / $1 - SLOT_OVERHEAD)) ]
}

NAMES=()
STATUSES=()
TIMES=()
NOTES=()
ANY_FAILED=0

record() { # <name> <status> <seconds or -> <note>
	NAMES+=("$1")
	STATUSES+=("$2")
	TIMES+=("$3")
	NOTES+=("${4:-}")
	[ "$2" = FAILED ] && ANY_FAILED=1
	printf '%-10s %-11s %s\n' "$1" "$2" "$3" >&2
}

# Is the binary there on both guests? mpiexec runs the same path on each.
have_binary() {
	[ -x "$1" ] && ssh -o BatchMode=yes cxl-device test -x "$1" 2>/dev/null
}

# run_one <row name> <binary> <np> <slots needed> [program args...]
run_one() {
	local name=$1 bin=$2 np=$3 slots=$4 log t0 t1 rc=0
	shift 4
	if ! have_binary "$bin"; then
		record "$name" SKIPPED - "no $(basename "$bin") on both guests"
		return
	fi
	log=$LOGS/$name.log
	echo "==> $name: $np PEs, log $log" >&2
	local env_cmd=(env)
	if [ "$slots" -gt "${UCX_CXL_SLOTS:-4}" ]; then
		env_cmd+=("UCX_CXL_SLOTS=$slots")
	fi
	t0=$(date +%s.%N)
	"${env_cmd[@]}" "$SCRIPT_DIR/run-shmem.sh" --np="$np" "${PASSTHRU[@]}" \
		"$bin" "$@" >"$log" 2>&1 || rc=$?
	t1=$(date +%s.%N)
	local secs
	secs=$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.1f", b - a }')
	if [ "$rc" -eq 0 ] &&
		grep -Eq 'Verification[[:space:]]*=[[:space:]]*SUCCESSFUL' "$log"; then
		record "$name" SUCCESSFUL "$secs s"
	else
		record "$name" FAILED "$secs s" "exit $rc"
	fi
}

IFS=, read -ra BENCH_LIST <<<"$BENCHMARKS"
for b in "${BENCH_LIST[@]}"; do
	b=$(echo "$b" | tr '[:lower:]' '[:upper:]')
	lower=$(echo "$b" | tr '[:upper:]' '[:lower:]')
	case "$b" in
	DT)
		for g in BH WH SH; do
			nodes=$(dt_nodes "$CLASS" "$g")
			if [ -z "$nodes" ]; then
				record "DT-$g" SKIPPED - "unknown class $CLASS"
				continue
			fi
			np=$((NP > nodes ? NP : nodes))
			slots=$(((np + 1) / 2))
			if [ "$slots" -gt "$MAX_SLOTS" ]; then
				record "DT-$g" SKIPPED - "needs $np PEs, over $MAX_SLOTS slots per guest"
				continue
			fi
			if ! heap_fits "$slots"; then
				record "DT-$g" SKIPPED - "heap doesn't fit 1/$slots of the memdev; use a bigger --cxl-mem-size"
				continue
			fi
			run_one "DT-$g" "$NPB_SRC/C/bin/dt.$CLASS.x" "$np" "$slots" "$g"
		done
		continue
		;;
	IS) dir=C ;;
	EP | MG | BT | SP | CG | FT | LU) dir=Fortran ;;
	*)
		record "$b" SKIPPED - "unknown benchmark"
		continue
		;;
	esac
	case "$b" in
	IS | MG | CG | FT | LU)
		if ! is_pow2 "$NP"; then
			record "$b" SKIPPED - "needs a power-of-two PE count"
			continue
		fi
		;;
	BT | SP)
		if ! is_square "$NP"; then
			record "$b" SKIPPED - "needs a square PE count"
			continue
		fi
		;;
	esac
	run_one "$b" "$NPB_SRC/$dir/bin/$lower.$CLASS.$NP" "$NP" "$(((NP + 1) / 2))"
done

# --- Table --------------------------------------------------------------------
echo
echo "NPB class $CLASS, --np=$NP (DT: at least as many PEs as graph nodes)"
printf '%-10s  %-11s  %12s  %s\n' Benchmark Status "Wall time" Note
printf '%-10s  %-11s  %12s  %s\n' ---------- ----------- ------------ ----
for i in "${!NAMES[@]}"; do
	t=${TIMES[$i]}
	if [ "$t" != - ]; then
		t=$(awk -v s="$t" 'BEGIN {
			if (s >= 60) printf "%dm %04.1fs", int(s / 60), s - 60 * int(s / 60)
			else printf "%.1fs", s }')
	fi
	printf '%-10s  %-11s  %12s  %s\n' "${NAMES[$i]}" "${STATUSES[$i]}" "$t" "${NOTES[$i]}"
done
echo
echo "Logs: $LOGS"
exit "$ANY_FAILED"
