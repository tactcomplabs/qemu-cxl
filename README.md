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

```
cd kernel
make ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- cxl_riscv_defconfig
grep -E 'CONFIG_CXL_ACCEL_(CORE|NATIVE_PCI)=' .config   # both should be =y
make ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- -j"$(nproc)" Image modules
cd ..
```

Run the commands one at a time. The build ends with
`Kernel: arch/riscv/boot/Image is ready`.

## 5. Build the guest images

```
./scripts/host/build-images.sh --riscv
```

Run it from inside the repo. It downloads the Ubuntu 24.04 riscv64 image
(about 5 GB) and, for each VM, builds a disk under `images/`. For RISC-V it also:

- fetches the EDK2 firmware (`qemu-efi-riscv64`) into `~/fw` and creates the
  per-VM UEFI variable stores `~/fw/vars-host.fd` and `~/fw/vars-device.fd`
- installs the kernel modules and copies `arch/riscv/boot/Image` to
  `/boot/Image-cxl` in the guest
- adds a GRUB entry that boots that kernel by default
- writes a cloud-init seed that creates your account

Re-run it whenever you rebuild the kernel, so the guest kernel and modules match.
It overwrites the existing disks.

## 6. Boot the VMs

Use one terminal per VM and keep both open; each shows the VM console.
Start the host first, because the device connects to the host's socket.

```
./scripts/host/start-host.sh --riscv --uefi        # terminal 1
./scripts/host/start-device.sh --riscv --uefi      # terminal 2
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
