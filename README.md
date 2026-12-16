# Running the CXL VMs on RISC-V

This builds and boots two RISC-V VMs (host and device) with the `cxl-accel`
type-2 device, matching the x86 `q35,cxl=on` setup. RISC-V gets ACPI (which CXL
discovery needs) only through UEFI, so the VMs boot EDK2 -> GRUB -> the kernel
from this repo. Always pass `--riscv --uefi` to the start scripts.

## 1. Prerequisites (Ubuntu 24.04)

```
sudo apt install build-essential git python3 python3-venv ninja-build pkg-config \
  libglib2.0-dev libpixman-1-dev libslirp-dev libfdt-dev \
  flex bison bc libssl-dev libelf-dev libncurses-dev cpio rsync kmod dwarves zstd xz-utils \
  gcc-riscv64-linux-gnu \
  qemu-utils cloud-image-utils cloud-guest-utils e2fsprogs wget
```

`libslirp-dev` provides the `-netdev user` networking the start scripts use.
Building the images needs `sudo` and the `nbd` kernel module on the host.

## 2. Clone

```
git clone -b riscv git@github.com:tactcomplabs/qemu-cxl.git
cd qemu-cxl
git submodule update --init kernel qemu
```

The `ucx` submodule is not needed for RISC-V. The kernel clone is several GB.

## 3. Build QEMU

```
cd qemu
mkdir -p build && cd build
../configure --target-list=riscv64-softmmu
make -j"$(nproc)"
cd ../..
```

Add `x86_64-softmmu` to the target list if you also want the x86 VMs. On a
shared machine use fewer jobs than `nproc`.

## 4. Build the kernel and modules

```bash
cd kernel
make ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- cxl_riscv_defconfig
grep -E 'CONFIG_CXL_ACCEL_(CORE|NATIVE_PCI)=' .config   # both should be =y
make ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- -j"$(nproc)" Image modules
cd ..
```
Run the commands one at a time. The build ends with
`Kernel: arch/riscv/boot/Image is ready`.
NOTE: The final `make` target will take a significant amount of time.


### Download OS image and install kernel modules
There are a couple of miscellaneous tasks that need to be completed before the QEMU VMs can be booted. This includes downloading the 
OS images (we use Ubuntu 24.04), allocating disk space for the VM, and installing the kernel modules. All of these tasks are bundled
into a single script:
```bash
cd .. && mkdir images
cd scripts/host
./build-images.sh
```
You will need `sudo` privileges to mount the disk and `qemu-img` should be in your `$PATH`.


### Set up default user profiles with cloud config
The previous script creates two cloud config files- `host-cidata.iso` and `device-cidata.iso`. Upon booting the VM, these files 
are received by `cloud-init`, which then sets up the default user account. Curiously, `cloud-init` fails to initialize before
the login prompt when booting with the custom kernel, locking us out of the machine. As a workaround, use the default kernel and
bootloader for the very first invocation to get the user profile set up:
```bash
./start-device.sh --first-run
./start-host.sh --first-run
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
your `~/.ssh/config`, which permits the shorthand `ssh cxl-host` and `ssh cxl-device`.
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
./scripts/host/sync-guests.sh [--host-only|--device-only]
```
This lands them in `~/guest`, `~/openshmem-npbs`, and `~/shmem_cxl_rma.c` on each guest, and initializes the NPB submodule
first if needed. It uses the `cxl-host`/`cxl-device` entries from `~/.ssh/config` (and their key) if you added them above;
otherwise it asks for each guest's password once. Re-run it whenever you edit any of
these files. Files built inside the guests are left alone.


### Default Guest-side Building
Building on the guests can be done in a straight-shot with `build-all.sh`, which builds OpenUCX, OSSS OpenSHMEM (and its
prerequisites), and the NAS Parallel Benchmarks. This is the simplest and recommended way to prepare the guests to
execute the benchmarks. After running `sync-guests.sh` on the host, run the following in both guests:
```bash
sudo apt update # Install necessary packages below
sudo apt install gcc g++ gfortran make autoconf libtool bear flex autoconf \
                 automake libtool libevent-dev pkg-config libhwloc-dev zlib1g-dev
./guest/build-all.sh [--ucx=<dir>] [--osss=<dir>] [--src=<dir>]   \
                     [--classes=<S,W,...>] [--nprocs=<n>]          \
                     [--cxl-test=<file>] [--debug]
# Build the RMA transport test (optional, separate from NPB)
./guest/build-all.sh --cxl-test=$HOME/shmem_cxl_rma.c
```
There are valid defaults for the script, so all arguments are optional.

### Other Guest-side Minutiae
To allow OpenSHMEM to launch across the peer QEMU instances, they must have password-less access to each other 
via `ssh`. Run the following on `cxl-host`, then `cxl-device`, then `cxl-host` again in that order. The argument
should match whichever QEMU instance the script is ran on.
```bash
./guest/setup-shmem-net.sh <host|device>
```



- fetches the EDK2 firmware (`qemu-efi-riscv64`) into `~/fw` and creates the
  per-VM UEFI variable stores `~/fw/vars-host.fd` and `~/fw/vars-device.fd`
- installs the kernel modules and copies `arch/riscv/boot/Image` to
  `/boot/Image-cxl` in the guest
- adds a GRUB entry that boots that kernel by default
- writes a cloud-init seed that creates your account

Re-run it whenever you rebuild the kernel, so the guest kernel and modules match.
It overwrites the existing disks.


### Running the NAS Parallel Benchmarks
The NAS Parallel Benchmarks are based off the OSSS OpenSHMEM implementation, found [here](https://github.com/openshmem-org/openshmem-npbs.git). The attached submodule implements the missing upstream
The NPB submodule must be built on both guest VMs. `sync-guests.sh` copies it into both guests. Execute the entire suite with 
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

Press nothing at GRUB; it boots the `CXL kernel (RISC-V)` entry after a few
seconds. `--first-run` is not needed on RISC-V. The first boot takes a few
minutes under emulation while cloud-init creates the account.

SSH ports are derived from your user ID:

```
HOST_PORT=$(( (1 + UID) % 48127 + 1024 ))
DEVICE_PORT=$(( UID % 48127 + 1024 ))
ssh -p $HOST_PORT $USER@localhost      # host VM
ssh -p $DEVICE_PORT $USER@localhost    # device VM
```

Log in as the user who ran `build-images.sh`, with the password `password`.
After rebuilding the images the SSH host keys change, so clear the old ones:

```
ssh-keygen -R "[localhost]:$HOST_PORT"
ssh-keygen -R "[localhost]:$DEVICE_PORT"
```

Check a VM with `cat /proc/cmdline` (it should start with
`BOOT_IMAGE=/boot/Image-cxl`) and `ls /dev/cxl_accel*`.

## 7. Build and copy the tests

The guests have no compiler, so cross-compile statically on the build machine:

```
mkdir -p tests-bin
for f in tests/*.c; do
  riscv64-linux-gnu-gcc -static -O2 -Wall -o tests-bin/$(basename "${f%.c}") "$f" || echo "FAILED: $f"
done
for p in $HOST_PORT $DEVICE_PORT; do
  ssh -p $p $USER@localhost 'mkdir -p ~/tests'
  scp -P $p tests-bin/* $USER@localhost:~/tests/
done
```

## 8. Run the tests

The tests open `/dev/cxl_accel*`, so they need `sudo`. Both VMs must be running.
See the test descriptions in the main README for what each one checks.

- Register check, in either VM. It dumps the DVSEC and component registers and
  reads device memory:
  ```
  sudo ~/tests/cxl_accel_reg_test
  ```
- Peer write, in the device VM:
  ```
  sudo ~/tests/cxl_peer_write
  ```
- Local read, in the host VM, after the peer write:
  ```
  sudo ~/tests/cxl_local_read
  ```

## Troubleshooting

- **A start script returns to the prompt at once.** QEMU's errors go to a log,
  not the terminal. Read `/tmp/cxl-host-$USER.log` (or `cxl-device`).
- **A stale socket blocks the host.** If no QEMU is running, delete
  `/tmp/cxl-accel-$USER.sock` and start again. Do not delete it while the host
  VM is running.
- **SSH says the host identification changed.** Run the `ssh-keygen -R` lines
  above. The images were rebuilt.
- **The register test reports `access to device memory faulted (link down?)`.**
  The peer VM is not running. Start the host first, then the device.
- **Login fails.** The account comes from `$USER` when `build-images.sh` ran,
  with the password `password`. The configuration is in
  `/var/lib/cloud/seed/nocloud-net` in the image.

## Known limitations

- Emulation only (TCG), so boots and tests are slow.
- `cxl_test_msix_interrupt` is not supported on RISC-V yet; it needs AIA/MSI-X
  support in the virt machine.
- The `cxl-accel` device skips QEMU's direct-passthrough memory alias, so guest
  accesses to the CXL window are forwarded to the peer VM.
