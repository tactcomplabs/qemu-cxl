# QEMU_CXL 
Base repository for CXL Type 2 development project

## Build Instructions
This project depends upon custom forks of QEMU and the Linux kernel, which are available as submodules. The submodules are
fetched over ssh, so you need a GitHub account with access to them and an [SSH key](https://docs.github.com/en/authentication/connecting-to-github-with-ssh).
```bash
git clone git@github.com:tactcomplabs/qemu-cxl.git
cd qemu-cxl
```

This base repository has two branches: `main`, which targets x86 environments and `riscv`, which targets
RV64. For building the latter, check out its branch before proceeding:
```bash
git checkout riscv # RV64 only
```
Everything after this point is the same for both. Unless noted otherwise, run the commands from the root of the repository.

### Prepare Host Machine
This project's dependencies for the physical host are handled via an install script. Run:
```bash
scripts/host/prepare-host.sh [--debug] [--nprocs=<n>]
```
which pulls in and builds the arch-specific version of QEMU and the Linux kernel. If any Ubuntu packages are missing, it
stops and prints the `apt` command that installs them. As building the kernel is a time-intensive task, we suggest allocating
multiple cores for `make`. Run the script again after pulling new changes or switching branches.

### Download OS image and install kernel modules
There are a couple of miscellaneous tasks that need to be completed before the QEMU VMs can be booted. This includes downloading the 
OS images (we use Ubuntu 24.04), allocating disk space for the VM, and installing the kernel modules. All of these tasks are bundled
into a single script:
```bash
scripts/host/build-images.sh
```
You will need `sudo` privileges to mount the disk. Running it again replaces the VM disks, clobbering anything stored on them.

### Set up default user profiles with cloud config
The previous script creates two cloud config files- `host-cidata.iso` and `device-cidata.iso`. Upon booting the VM, these files 
are received by `cloud-init`, which then sets up the default user account. Curiously, `cloud-init` fails to initialize before
the login prompt when booting with the custom kernel, locking us out of the machine. As a workaround, use the default kernel and
bootloader for the very first invocation to get the user profile set up. Each VM takes over its terminal, so use one terminal per VM:
```bash
scripts/host/start-device.sh --first-run
scripts/host/start-host.sh --first-run
```
The default username is the same as the host (i.e. the result of `echo $USER`), and the password is `password`. Any subsequent boots
of device and host VM should omit the `--first-run` flag.

### Accessing the guests over ssh
Each VM forwards a host-side port to its sshd. The ports are derived from your UID, as to prevent port collisions from concurrent users on a shared machine. To print yours:
```bash
source scripts/host/vm-env.sh
echo "host: $(vm_ssh_port host)  device: $(vm_ssh_port device)"
```
Then `ssh -p <port> $USER@localhost` reaches that guest. We recommend adding the following to
your `~/.ssh/config`:
```
Host cxl-host
    HostName localhost
    Port <host port>
Host cxl-device
    HostName localhost
    Port <device port>
```
If you rebuild the disk images, the guests get new host keys, and ssh refuses to connect until the old ones are removed with `ssh-keygen -R "[localhost]:<port>"`.

### Copy guest-side files into the guests
The guests need `scripts/guest`, the `openshmem-npbs` submodule, and the `shmem_cxl_rma` test from this repo. With both VMs
running on the custom kernel, copy them in from the host (the script can be run from anywhere in the repo):
```bash
scripts/host/sync-guests.sh [--host-only|--device-only]
```
This lands them in `~/scripts`, `~/openshmem-npbs`, and `~/shmem_cxl_rma.c` on each guest, and initializes the NPB submodule
first if needed. It uses the `cxl-host`/`cxl-device` entries from `~/.ssh/config` (and their key) if you added them above.
Otherwise, it asks for each guest's password once. Re-run it if any of these files are edited. Files built inside the guests are left alone.

### Default Guest-side Building
Building on the guests can be done in a straight-shot with `build-all.sh`, which builds OpenUCX, OSSS OpenSHMEM (and its
prerequisites), and the NAS Parallel Benchmarks. This is the simplest and recommended way to prepare the guests to
execute the benchmarks. After running `sync-guests.sh` on the host, run the following in both guests, from the home directory:
```bash
sudo apt update
sudo apt install gcc g++ gfortran make autoconf libtool bear flex autoconf \
                 automake libtool libevent-dev pkg-config libhwloc-dev zlib1g-dev
./scripts/build-all.sh [--ucx=<dir>] [--osss=<dir>] [--src=<dir>]   \
                     [--classes=<S,W,...>] [--nprocs=<n>]          \
                     [--cxl-test=<file>] [--debug]
# Build the RMA transport test (optional, separate from NPB)
./scripts/build-all.sh --cxl-test=$HOME/shmem_cxl_rma.c
```
There are valid defaults for the script, so all arguments are optional.

### Other Guest-side Minutiae
To allow OpenSHMEM to launch across the peer QEMU instances, they must have password-less access to each other 
via `ssh`. Run the following on `cxl-host`, then `cxl-device`, then `cxl-host` again in that order. The argument
should match whichever QEMU instance the script is ran on.
```bash
./scripts/setup-shmem-net.sh <host|device>
```

Optionally, run the following script to avoid having to run benchmarks with `sudo`.
```bash
./scripts/setup-cxl-perms.sh
newgrp cxl
```
The `setup-cxl-perms` script adds `$USER` to a new `cxl` group, which takes ownership of the exposed `cxl_accel` device. If the `newgrp` command fails, log out and log back in again. Ensure that `/dev/cxl_accel0` and `/dev/cxl_accel_local0` have `cxl` as the group owner. 

## Building and Running the NAS Parallel Benchmarks
The NAS Parallel Benchmarks are based off the OSSS OpenSHMEM implementation, found [here](https://github.com/openshmem-org/openshmem-npbs.git). The attached submodule implements the missing upstream
benchmarks (CG, FT, LU, and DT), as well as some minor patches to silence compiler warnings.
The NPB submodule must be built on both guest VMs. `sync-guests.sh` copies it into both guests. Build the benchmarks with:
```bash
./build-npb.sh [--prefix=<dir>] [--src=<dir>] [--benchmarks=<list>] [--classes=<list>] [--nprocs=<n>]
```
By default, the script builds every benchmark under Class S sizing. Both `--benchmarks` and `-classes` take comma-separated lists if the defaults do not suffice. Once all the binaries are built, execute the entire suite with: 
```bash
./scripts/run-all.sh [--np=<n>] [--class=<c>]
```
The above invocation assumes the default install and prefix directories, so pass `--prefix, --ucx, --src`, et. al if needed. To run individual benchmarks, 
use `run-shmem.sh`:
```bash
./scripts/run-shmem.sh [--np=<n>] [--prefix=<dir>] [--ucx=<dir>] <program> [args...]
```
(e.g. to run IS): 
```bash
./scripts/run-shmem.sh --np=4 ~/openshmem-npbs/C/bin/is.S.4
```
## Other Info

### Userspace Unit Testing
The simplest way to verify that the QEMU-emulated CXL Type 2 device itself is functioning correctly to communicate with the peer instance 
is testing from the userspace of the QEMU guest instances. To this end, the `tests/` directory contains multiple tests that 
can be easily compiled with `gcc` and executed within the QEMU guests. Note that they rely on the `cxl-common.h` header file 
to be compiled. `scp` can be used to copy the files to the guests via ssh (e.g. `scp -P <port> tests/*.c tests/*.h $USER@localhost:~`,
with the port from "Accessing the guests over ssh" above).
- `cxl_accel_reg_test.c`: Opens and `mmap`s the CXL accel device; prints out DVSEC info, writes to peer and reads from peer 
for correctness checking ("readback test")
- `cxl_peer_write.c`: Opens and `mmaps` the CXL accel device, performs readback test on peer memory (with values different than
the above test); can be executed either on device or host, but intended to be executed prior to `cxl_local_read.c`
- `cxl_local_read.c`: Opens and `mmap`s the CXL local accel device, reads back for correctness; this test performs no writing and 
relies on `cxl_peer_write.c` having been executed on the peer to function correctly, since it checks for the values written by 
that test from the peer QEMU instance
- `cxl_test_msix_interrupt.c`: Verifies the `cxl-accel` peer link status interrupt; see the file itself for a full explanation

Note that `cxl_peer_write.c` and `cxl_local_read.c` can both be executed on either the "host" QEMU instance or the "device" QEMU 
instance, as long as the writing portion is executed completely first and the reading portion is executed on the other QEMU instance.
In addition to userspace testing, the QEMU emulated CXL Type 2 device can be tested in isolation without a full guest instance. See `docs/cxl_qmp.md` for more information.

### Sizing the CXL device memory
Each VM's `cxl-accel` device is backed by 256 MiB of host RAM by default. The UCX transport splits this memory into one slot per
process, so a larger size leaves more room when running more processes per guest. Set it with `--cxl-mem-size` (or the
`CXL_MEM_SIZE` environment variable), and give both VMs the same size:
```bash
./start-device.sh --cxl-mem-size=512M
./start-host.sh --cxl-mem-size=512M
```
The size must be a multiple of 256M and at most 512M, so the only choices are 256M and 512M. Larger sizes are rejected: the local
memory is exposed through a 32-bit BAR (`/dev/cxl_accel_local0`), and SeaBIOS cannot fit a 1G one into the guest's 32-bit PCI
address space, so the VM would hang before the kernel starts. The guest driver reads the size from the device, so it needs
no changes. Each VM takes this memory from the physical host in addition to its 8G of guest RAM.

### Step-by-Step Guest-side Building
If for some reason the above `build-all.sh` flow is infeasible, we provide a more detailed set of instructions below.

Once the two guest machines are successfully booted with the custom kernel and the guest-side files have been copied in with
`sync-guests.sh` (see above), there are a couple of configurations that need to be made. Building and installing OpenUCX, OSSS OpenSHMEM, and its prerequisites requires the following 
packages. Inside of the guests, run:
```bash
sudo apt update
sudo apt install gcc g++ gfortran make autoconf libtool bear flex autoconf \
                 automake libtool libevent-dev pkg-config libhwloc-dev zlib1g-dev
./scripts/setup-cxl-perms.sh
newgrp cxl
git clone https://github.com/tactcomplabs/ucx-cxl.git ucx
./scripts/build-openucx.sh [--prefix=<prefix_dir>] [--debug]
```
The guest scripts share default install locations, set in `scripts/guest/guest-env.sh`: OpenUCX goes to
`$HOME/ucx/install` (same for `--debug` builds), and OSSS OpenSHMEM and its prerequisites go together to `$HOME/.local`.
With the defaults, no `--prefix`/`--ucx` options are needed anywhere. If you override a prefix, pass the same one to
every subsequent script (`build-osss.sh --ucx`, `build-npb.sh --prefix`, `run-shmem.sh --prefix/--ucx`), and keep OpenUCX
and OpenSHMEM in separate prefixes. Run:
```bash
./scripts/build-osss.sh [--prefix=<prefix_dir>] [--debug] [--ucx=<ucx_dir>]
```

This will build and install OSSS OpenSHMEM and its prerequisites (PMIx, Open MPI), all to the one prefix.

Finally, run `setup-shmem-net.sh` (mentioned above) on each VM to setup the ssh connection. 

