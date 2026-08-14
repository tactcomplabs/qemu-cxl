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
../configure --target-list=x86_64-softmmu,riscv64-softmmu \ 
--enable-kvm \
--enable-slirp \ 
--enable-virtfs \
--enable-debug \
--disable-docs
make -j
```
It may be useful to add the `qemu-system-x86_64` executable to your system path:
```bash
export PATH=$PWD:$PATH # this session only, from inside QEMU build dir
echo "export PATH=/path-to-qemu-cxl/qemu/build:\$PATH" >> ~/.bashrc # for every subsequent session
```


### Build Linux kernel
Build the custom Linux kernel, which contains the CXL Type 2 drivers. This uses the default `.config` file for determining which 
kernel modules to build.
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
cd scripts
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
