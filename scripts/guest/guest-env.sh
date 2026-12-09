# Source this file; do not execute it.
#
# Canonical guest-side locations, shared by the scripts in this directory so
# that their defaults agree. Each script's --prefix/--ucx/--osss/--src option
# still overrides them.
#
# Usage:
#   source "$(dirname "${BASH_SOURCE[0]}")/guest-env.sh"

# UCX (the ucx-cxl fork), for release and --debug builds alike, so OSSS and
# run-shmem.sh always agree on which UCX they use
GUEST_UCX_PREFIX=$HOME/ucx/install

# PMIx, Open MPI and OSSS OpenSHMEM, all in one prefix: mpiexec and OSSS must
# come from the same install, and OSSS and Open MPI are built against its PMIx.
# run-shmem.sh puts UCX ahead of it on LD_LIBRARY_PATH, so a stray UCX installed
# here can't shadow GUEST_UCX_PREFIX.
GUEST_OSSS_PREFIX=$HOME/.local

# Where sync-guests.sh copies the openshmem-npbs submodule
GUEST_NPB_SRC=$HOME/openshmem-npbs

# Silence unused environment variable warning when running OpenUCX
UCX_WARN_UNUSED_ENV_VARS=n
