# OpenSHMEM NAS Parallel Benchmarks over CXL

How to run the OpenSHMEM port of the NAS Parallel Benchmarks on OSSS
OpenSHMEM ([openshmem-org/osss-ucx](https://github.com/openshmem-org/osss-ucx)),
linked against our UCX fork. All traffic between the two guests goes through
the `cxl` UCT transport. The benchmarks are the `openshmem-npbs` submodule, our
fork (`tactcomplabs/openshmem-npbs`, branch `main`) of
[openshmem-org/openshmem-npbs](https://github.com/openshmem-org/openshmem-npbs);
it is copied into each guest and built there. OSSS is not a submodule: it is
cloned and built inside each guest. The project-side pieces:

| Path | What |
|---|---|
| `scripts/guest/setup-shmem-net.sh` | Private guest-to-guest network for the launcher, ssh, ptrace scope |
| `scripts/guest/build-osss.sh` | PMIx, Open MPI (as launcher) and OSSS, against our UCX |
| `scripts/guest/build-npb.sh` | Fortran shim, the benchmarks, and optionally `shmem_cxl_rma` |
| `scripts/guest/run-shmem.sh` | Launch a program on both guests with the right environment |
| `tests/shmem/shmem_cxl_rma.c` | OpenSHMEM test of every transport path, below |
| `openshmem-npbs/fshmem/` | Fortran SHMEM bindings, `mpp/shmem.fh`, stand-in `mpif.h`/`mpi.h` |
| `openshmem-npbs/config/make.def` | NPB build configuration; `C/config/make.def` and `Fortran/config/make.def` are symlinks to it |

## What runs where

Each guest runs up to `UCX_CXL_SLOTS` (default 4) PEs, one per memdev slot
(see [parallel_ucx_plan.md](parallel_ucx_plan.md) §2.1). With 4 PEs, PEs 0-1
run on `cxl-host` and PEs 2-3 on `cxl-device`.

| Traffic | UCP path | cxl operation |
|---|---|---|
| Put/get on the symmetric heap (`shmem_malloc`) between guests | Native RMA | `put_short`, `put_zcopy`, `get_zcopy` (and bcopy) |
| Put/get on static data (globals, COMMON blocks) between guests | RMA emulated over active messages | `am_short`/`am_bcopy` FIFO |
| All atomics between guests | AMO emulated over active messages | `am_short`/`am_bcopy` FIFO |
| Anything between PEs on the same guest | `posix`/`sysv` AM (heap RMA emulated over it) | none |

Static data can't use cxl RMA: OSSS registers it by address, and the cxl MD
can only hand out memory inside its memdev (no `mem_reg`). In the upstream NPB
sources all symmetric data is static (globals, COMMON, `SAVE`), so every
transfer would take the AM path. Our fork moves the buffers that peers write
into or read from to the symmetric heap, so that their bulk traffic takes
native cxl RMA:

| Benchmark | On the heap | Remote access |
|---|---|---|
| IS | `key_buff2`, `recv_count`, `recv_displ` (`shmem_malloc`) | Key redistribution puts, count puts, displacement gets |
| MG | `buff`, the halo buffers (`globals.h`) | Halo puts |
| BT, SP | `out_buffer` (`npbrma.f`) | Neighbours' `shmem_double_get` |
| CG | `exch_buf` (`exchbuf.h`), `q`, `r` | Pairwise exchange puts and transpose puts |
| FT | `u0`, `u1`, `u2` (one block, original padding kept) | Transposes (`shmem_alltoall64`) |
| LU | `buf1`, `buf2`, and the `exchange_1` slots and flags `xbuf_*`, `xflg_*` (`applu.incl`) | Halo puts, wavefront plane and flag puts |
| DT | Receive slots | Arc puts (C, `shmem_malloc` from the start of the port) |

The Fortran benchmarks allocate through Cray pointers and `shpalloc`, which
`fshmem` implements over `shmem_malloc`. Like `shmem_malloc`, it is collective,
so every PE allocates the same sizes in the same order, including the PEs that
BT and SP leave idle. Its length is in 32-bit words.

To see which path UCP chose, set `UCX_PROTO_INFO=y`. Heap transfers between
guests should show `cxl/cxl0` for `ucp_put*`/`ucp_get*`.

Same-guest heap RMA is emulated over `posix`/`sysv` active
messages: the target PE writes the data into its own mapping. The `posix`/`sysv`
RMA operations can't reach the heap directly either, because the memdev
wasn't allocated by their MD. The cost is that large same-guest transfers,
which would be copied only once under `cma`, now go through the shared-memory FIFO. This
takes two copies and requires the target PE to make progress. Cross-guest traffic
is unchanged.

## Benchmarks

| Benchmark | Language | PEs | Notes |
|---|---|---|---|
| IS | C | power of two | n/a |
| EP | Fortran | any | Almost no communication: a few reductions |
| MG | Fortran | power of two | Halo exchange with `shmem_double_put` |
| BT | Fortran | square | `shmem_double_get` |
| SP | Fortran | square | `shmem_double_get` |
| CG | Fortran | power of two | Ported from NPB 3.3.1. Pairwise `shmem_double_put` + barrier; see the top of `cg.f` |
| FT | Fortran | power of two | Ported from NPB 3.3.1. Transposes are `shmem_barrier_all` + `shmem_alltoall64` over active sets; see the top of `ft.f` |
| LU | Fortran | power of two | Ported from NPB 3.3.1. Halos are `shmem_double_put` + barrier; the `blts`/`buts` wavefront is put + `shmem_fence` + epoch flag per k-plane, below; see the top of `lu.f` and `exchange_1.f` |
| DT | C | ≥ graph nodes | Ported from NPB 3.3.1. One graph node per PE; arcs are `shmem_double_put` + `shmem_fence` + flag, waited on with `shmem_long_wait_until`; see the top of `dt.c`. Takes the graph (`BH`, `WH` or `SH`) as its argument |

DT is one binary per class (`dt.<class>.x`) for any PE count, but node *i* of
the graph runs on PE *i*, so it needs at least as many PEs as the graph has
nodes (spare PEs only participate in the final barrier). Class S needs 5 PEs for `BH`
and `WH` and 12 for `SH`, so `SH` needs 6 PEs per guest:
`UCX_CXL_SLOTS=6` (at most 16, `UCT_CXL_MAX_SLOTS`), which `run-shmem.sh`
passes to both guests. With 6 slots of the 256 MB memdev, each slot's RMA region
is about 42 MB, so the default `SHMEM_SYMMETRIC_SIZE=32M` still fits. More slots
need a bigger memdev: start both VMs with `--cxl-mem-size` (see the README), and
UCX picks up the size from the driver. With the default heap:

| DT runs | PEs | Slots per guest | Smallest `--cxl-mem-size` |
|---|---|---|---|
| Class S `SH` | 12 | 6 | 256M |
| Class W `BH`, `WH` | 11 | 6 | 256M |
| Class A `BH`, `WH` | 21 | 11 | 512M |
| Class W `SH` | 32 | 16 | 1G (a 512M memdev leaves 31.7 MB per slot) |

The sizes only account for the heap fitting: class W and A haven't been run. 11
and 16 slots per guest were tested with class S `SH` on 22 and 32 PEs. More than
8 PEs per guest oversubscribe its 8 vCPUs, so `run-shmem.sh` then turns off
`mpiexec`'s core binding, and anything emulated over active messages gets very
slow, as the target PE has to be scheduled to reply. Class A `SH` and class B and up need more
than 16 slots per guest. `run-all.sh` skips the runs that don't fit.

**LU's wavefront.** `blts` sweeps k upwards, and each PE waits for k-plane
data from its north and west neighbours, computes, and sends south and east;
`buts` sweeps back down in the opposite directions. Only some PEs are busy at
any moment, so the exchange (`exchange_1.f`) can't use barriers. Each PE has a
receive slot per direction and per k-plane (on the symmetric heap, with their
pointers in `/xch1/` in `applu.incl`), each with an integer flag. The sender puts the plane, calls `shmem_fence`, and sets
the flag with `shmem_int4_p` to the current epoch; the receiver waits for
`flag >= epoch` with `shmem_int4_wait_until`. `ssor` increments the epoch,
identically on every PE, at the start of each time step, and ends each step's
sweeps with a barrier, so a slot is never overwritten before it has been read
and no acks are needed. The other exchanges (`exchange_3` for `rhs`/`erhs`,
`exchange_4/5/6` for the surface integral) are barrier, put, barrier, unpack,
with a receive buffer per direction. `pintgr` exchanges only on the PEs that
hold the face being integrated, so every PE calls `exchange_5/6` with an
`active` flag that gates the put and the unpack and keeps the barriers matched.

The slots and flags are on the symmetric heap, so between the guests the data
put and the flag put per neighbour per k-plane are native cxl RMA, each
through VM exits. At class S on 4 PEs (2×2 grid), each PE sends about 1,000
planes of 200 bytes and receives as many. 

**Fortran.** OSSS has no Fortran bindings. `openshmem-npbs/fshmem` provides the
routines the benchmarks call, and the benchmarks are compiled with
`OSH_CC=gfortran oshcc`. The shim ignores the pSync arrays the benchmarks pass
and uses a pool of its own. The benchmarks' pSync arrays are sometimes the
wrong size (broadcast-sized arrays passed to reductions in EP and MG), are
reused by back-to-back collectives without a barrier (MG), and are 4-byte
`INTEGER`s where C uses `long`. The benchmarks reference MPI only for
`MPI_Wtime` and a few constants, so the shim's stand-in `mpif.h` and its
`mpi_wtime_` remove the MPI dependency.

**`start_pes`.** OSSS's deprecated `start_pes()` (which IS calls; the Fortran
benchmarks reach it through the shim) calls only its internal `shmemc_init()`.
It skips the rest of `shmem_init()`: the collectives table, so the first
barrier jumps to a NULL pointer, plus the progress threads and the `atexit`
finalize. `libfshmem.a` defines its own `start_pes()` that calls `shmem_init()`,
and `make.def` links it into IS ahead of `libshmem`, so the override wins.

## Setup

See the steps in README.md. The `build-all.sh` workflow builds OpenSHMEM, the NPB suite, and 
of all its dependencies. 

## Running

From either guest, the entire suite can be run with:

```bash
cd ~/scripts
./run-all.sh [--np=<n>] [--class=<c>] [--benchmarks=<list>]
```

This scripts uses the default options set by `guest-env.sh` for the dependencies' prefix directories.
Use `./run-all.sh --help` for more details on how to override.

`run-shmem.sh` sets these defaults. Any `UCX_*` or `SHMEM_*` variable in your
environment overrides them and is passed to every PE. The runner script also sets the following
UCX environment variables

| Variable | Default | Why |
|---|---|---|
| `UCX_TLS` | `cxl,posix,sysv,self` | Only cxl between guests (no TCP over the management link). No `cma`: it can't write into the memdev heap of a same-guest PE  |
| `UCX_ALLOC_PRIO` | `md:cxl` | Put the symmetric heap in the memdev. UCX's default order tries `thp` first, which would land it in ordinary RAM and turn heap RMA into AM emulation too |
| `SHMEM_PROGRESS_THREADS` | `0-<np-1>` | Emulated RMA/AMO is executed by the target PE, so every PE needs a thread polling the worker. `shmem_wait_until` doesn't progress the worker on x86. OSSS's `all` only starts a thread on node leaders, so the PEs are listed |
| `SHMEM_SYMMETRIC_SIZE` | `32M` | Must fit a memdev slot's RMA region: memdev size / `UCX_CXL_SLOTS`, less 264 KiB (~64 MB with 4 slots of the default 256 MB memdev) |

## Results

Guest runs from `run-all.sh` on x86: class S, 4 PEs (2 per guest), except
DT, which runs with one PE per graph node (5 for `BH` and `WH`, 12 for `SH`
with `UCX_CXL_SLOTS=6`). Defaults from `run-shmem.sh`
(`UCX_TLS=cxl,posix,sysv,self`), UCX release build, one run each, all
verifying `SUCCESSFUL`. Wall time is the `real` time of `run-shmem.sh`,
including `mpiexec` startup. There are two runs. The static run (2026-12-04)
predates the move of the remote buffers to the symmetric heap
(`openshmem-npbs` 34319c8), so its transfers used AM emulation. The heap run
(2026-12-09) is with that change.

| Run | PEs | Wall time (orig.) | Wall time (heap) |
|---|---|---|---|
| IS class S | 4 | 27.0 s | 16.2 s 
| EP class S | 4 | 1.6 s | 2.4 s 
| MG class S | 4 | 20.9 s | 17.9 s 
| BT class S | 4 | 2 min 14.7 s | 1 min 14.0 s 
| SP class S | 4 | 2 min 33.4 s | 1 min 14.6 s 
| CG class S | 4 | 1 min 39.9 s | 1 min 7.5 s 
| FT class S, 1D | 4 | 5 min 42.2 s | 2 min 2.2 s 
| LU class S | 4 | 30.9 s | 20.2 s 
| DT class S, BH | 5 | 3.4 s | 3.6 s 
| DT class S, WH | 5 | 5.8 s | 6.2 s 
| DT class S, SH | 12 (6 per guest) | 5.0 s | 4.5 s 

EP and DT are unchanged by the move (EP has no bulk transfers, and DT's slots
were already on the heap), so their differences between the runs are
run-to-run variation.