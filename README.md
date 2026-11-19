# QEMU_CXL 
Base repository for CXL Type 2 development project

## Build Instructions
This project depends upon custom forks of QEMU and the Linux kernel, which are available as submodules. We suggest you do a shallow clone of this
repository, since the dependencies are quite large.
```bash
git clone  --recurse-submodules --shallow-submodules https://github.com/tactcomplabs/qemu-cxl.git
cd qemu-cxl
```

### Build QEMU
Build the custom QEMU submodule from source, which contains the emulated CXL Type 2 device `cxl-accel`. Exercise the usual caution with `make -j`  
```bash
cd qemu
mkdir build && cd build
../configure --target-list=x86_64-softmmu,riscv64-softmmu --enable-debug --disable-docs
make -j
```
It may be useful to add the `qemu-system-x86_64` executable to your system path:
```bash
export PATH=$PWD:$PATH # this session only, from inside QEMU build dir
echo "export PATH=/path-to-qemu-cxl/qemu/build:\$PATH" >> ~/.bashrc # for every subsequent session
```


### Build Linux kernel
Build the custom Linux kernel, which contains the CXL Type 2 drivers. This uses the default `.config` file for determining which 
kernel modules to build. For RISC-V builds, use the config file at `arch/riscv/cxl_riscv_defconfig` instead.
```bash
cd ../kernel
make olddefconfig
make -j
```
NOTE: The final `make` target will take a significant amount of time.


### Download OS image and install kernel modules
There are a couple of miscellaneous tasks that need to be completed before the QEMU VMs can be booted. This includes downloading the 
OS images (we use Ubuntu 24.04), allocating disk space for the VM, and installing the kernel modules. All of these tasks are bundled
into a single script:
```bash
cd .. && mkdir images
cd scripts/host
chmod +x build-images.sh
./build-images.sh
```
You will need `sudo` privileges to mount the disk and `qemu-img` should be in your `$PATH`.


### Set up default user profiles with cloud config
The previous script creates two cloud config files- `cidata-host.iso` and `cidata-device.iso`. Upon booting the VM, these files 
are received by `cloud-init`, which then sets up the default user account. Curiously, `cloud-init` fails to initialize before
the login prompt when booting with the custom kernel, locking us out of the machine. As a workaround, use the default kernel and
bootloader for the very first invocation to get the user profile set up:
```bash
./start-device.sh --first-run
./start-host.sh --first-run
```
The default username is the same as the host (i.e. the result of `echo $USER`), and the password is `password`. Any subsequent boots
of device and host VM should omit the `--first-run` flag.


### Default Guest-side Building
Building on the guests can be done in a straight-shot, though it requires some manual setup, as well as copying required scripts from 
the host. This is the simplest and recommended way to prepare the guests to execute NAS Parallel Benchmarks.
```bash
# From the host
scp -r scripts/guest $USER@cxl-host:~
scp -r scripts/guest $USER@cxl-device:~
scp -r naspb/shmem $USER@cxl-host:~
scp -r naspb/shmem $USER@cxl-device:~
scp naspb/changes.patch $USER@cxl-host:~
scp naspb/changes.patch $USER@cxl-device:~
```
Once these files have been copied to the guest instances, the guest-side building can proceed.
```bash
sudo apt update # Install necessary packages below
sudo apt install gcc g++ gfortran make autoconf libtool bear flex autoconf \
                 automake libtool libevent-dev pkg-config libhwloc-dev zlib1g-dev
./guest/build-all.sh [--ucx=<dir>] [--osss=<dir>] [--shim=<dir>] \
                     [--patch=<dir>] [--classes=<S,W,...>]       \
                     [--nprocs=<n>] [--debug]
```
There are valid defaults for the script, so all arguments are optional.

To allow OpenSHMEM to launch across the peer QEMU instances, they must have password-less access to each other 
via `ssh`. Run the following on `cxl-host`, then `cxl-device`, then `cxl-host` again in that order. The argument
should match whichever qemu instance the script is ran on.
```bash
./guest/setup-shmem-net.sh <host|device>
```
In addition, run the below script to avoid running with `sudo` anytime the CXL device is in use:
```bash
# Run on both guests to enable non-sudo CXL device access
./guest/setup-cxl-perms.sh
newgrp cxl # If this fails, an alternative is to log out and back in 
```


### Running the NAS Parallel Benchmarks
Now that setup and building is complete, benchmarks can be executed with the following:
```bash
./guest/run-shmem.sh [--np=<n>] [--prefix=<dir>] [--ucx=<dir>] <program> [args...]
```
`program` should be the path to one of the NPB binaries, which must exist at the same path on both guests.
Example invocation to run IS: `./guest/run-shmem.sh --np=4 --prefix=$HOME/.local --ucx=$HOME/ucx/install-release ~/openshmem-npbs/C/bin/is.S.4`


### Step-by-Step Guest-side Building
If for some reason the above `build-all.sh` flow is not feasible, below contains more information about the individual building 
scripts used by it. It is recommended to use the above flow instead if able.

Once the two guest machines are successfully booted with the custom kernel, there are a couple of configurations that
need to be made. Scripts intended for the VMs can be found at `scripts/guest`. Run the following from the host:
```bash
scp -r scripts/guest $USER@cxl-host:~
scp -r scripts/guest $USER@cxl-device:~
```
Building and installing OpenUCX, OSSS OpenSHMEM, and its prerequisites requires the following 
packages. Inside of the guests, run:
```bash
sudo apt update
sudo apt install gcc g++ gfortran make autoconf libtool bear flex autoconf \
                 automake libtool libevent-dev pkg-config libhwloc-dev zlib1g-dev
./guest/setup-cxl-perms.sh
newgrp cxl # If this fails, an alternative is to log out and back in 
git clone git@github.com:tactcomplabs/ucx-cxl.git ucx
./guest/build-openucx.sh [--prefix=<prefix_dir>] [--debug]
```
The `setup-cxl-perms` script adds `$USER` to a new `cxl` group, which takes ownership of the exposed `cxl_accel` device. This prevents
downstream applications (i.e. OpenUCX) from requiring `sudo` for reading and writing to the device.
Once OpenUCX is built, bear in mind the prefix it was installed to since you will need it for the following steps. It 
is recommended not to install OpenUCX and OpenSHMEM (and its prerequisites) to the same directory, as it can cause
some PATH issues later. If `build-osss.sh` is used with the `--prefix` switch, it should be given a prefix distinct from 
the one OpenUCX is installed to. Run:
```bash
./guest/build-osss.sh [--prefix=<prefix_dir>] [--debug] [--ucx=<ucx_dir>]
```

This will build and install OSSS OpenSHMEM and its prerequisites (PMIX, Open MPI).
It is necessary to supply the `--ucx=<ucx_dir>` 
unless you have installed `ucx` to `$HOME/ucx/install-debug`. If no prefix is supplied, the script will install 
OpenSHMEM and its prerequisites to `install` directories within each repository.

To allow OpenSHMEM to launch across the peer QEMU instances, they must have password-less access to each other 
via `ssh`. Run the following on `cxl-host`, then `cxl-device`, then `cxl-host` again in that order. The argument
should match whichever qemu instance the script is ran on.
```bash
./guest/setup-shmem-net.sh <host|device>
```

In order to build NPB, copy the supporting infrastructure from 
this repo to both qemu guest instances. Apply the included patch file 
to the NPB repo. Because most of NPB is written in fortran, the script for
building it requires `gfortran`; make sure it's installed then run the build 
script on both qemu guests. These steps are shown below:
```bash
# On host
scp -r naspb/shmem $USER@cxl-host:~
scp -r naspb/shmem $USER@cxl-device:~
scp naspb/changes.patch $USER@cxl-host:~
scp naspb/changes.patch $USER@cxl-device:~
# On both guests
git clone https://github.com/openshmem-org/openshmem-npbs.git && cd openshmem-npbs
git apply ../changes.patch && cd
./guest/build-npb.sh [--prefix=<dir>] [--shmem-src=<dir>] [--src=<dir>] [--classes=<S,W,...>] [--nprocs=<n>]
```
Now that UCX, OpenSHMEM, and the NAS Parallel Benchmarks are built, they can be executed with the following:
```bash
./guest/run-shmem.sh [--np=<n>] [--prefix=<dir>] [--ucx=<dir>] <program> [args...]
```
Run `./run-shmem`
Example invocation to run IS: `./run-shmem.sh --np=4 --prefix=$HOME/.local --ucx=$HOME/ucx/install-debug ~/openshmem-npbs/C/bin/is.S.4`


### Userspace Unit Testing
The simplest way to verify that the QEMU-emulated CXL Type 2 device itself is functioning correctly to communicate with the peer instance 
is testing from the userspace of the QEMU guest instances. To this end, the `tests/` directory contains multiple tests that 
can be easily compiled with `gcc` and executed within the QEMU guests. Note that they rely on the `cxl-common.h` header file 
to be compiled. `scp` can be used to copy the files to the guests via ssh. 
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
In addition to userspace testing, the QEMU emulated CXL Type 2 device can be tested in isolation without a full guest instance. See 
`docs/cxl_qmp.md` for more information.

