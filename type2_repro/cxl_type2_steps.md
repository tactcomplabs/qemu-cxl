# CXL Type-2 QEMU Testing Reproduction Guide

## VM Setup
Note: using Ubuntu 24.04 image following Colby setup, except with custom qemu build on the host
- Starting script: note that I've been building the kernel without any cxl devices attached
```
#!/bin/bash
if [[ $EUID > 0 ]]; then
  echo "Must run as root to use kvm (?)"
  exit
fi
if [[ $EUID = 0 ]]; then
  LOCAL_HOME=<your non-su home>
  LOCAL_WORK=$LOCAL_HOME/<path to helper-file dir>
fi
# NOTE: use custom cxl-qemu-host built from source! Don't mix up your binaries if you have multiple installations!
QEMU_BUILD_DIR=$LOCAL_HOME/cxl-qemu-host/build
QEMU_X86_64_BIN=$QEMU_BUILD_DIR/qemu-system-x86_64
L1_IMAGE=$LOCAL_WORK/drives/ubuntu-24.04-server-cloudimg-amd64.qcow2
SEED_IMAGE=$LOCAL_WORK/drives/seed.img
N_CPUS=16

$QEMU_X86_64_BIN \
  --enable-kvm \
  -M q35 \
  -cpu host \
  -m 8G \
  -smp 8 \
  -device virtio-net-pci,netdev=net0 \
  -netdev user,id=net0,hostfwd=tcp::2024-:22 \
  -drive if=virtio,format=qcow2,file=$L1_IMAGE \
  -drive if=virtio,format=raw,file=$SEED_IMAGE
```

- Populate sources list:
```
sudo cp /etc/apt/sources.list.d/ubuntu.sources /etc/apt/sources.list.d/ubuntu.sources~
sudo sed -Ei 's/^Types: deb$/Types: deb deb-src/' /etc/apt/sources.list.d/ubuntu.sources
sudo apt-get update
```
- Install build dependencies:
```
sudo apt update && \
    sudo apt build-dep -y linux linux-image-unsigned-$(uname -r) && \
    sudo apt install -y fakeroot llvm libncurses-dev dwarves
```
- Fetch custom kernel source: `git clone https://github.com/mmhonap/vfio-cxl-l1-kernel-rfc-v2.git --branch vfio-cxl-l1-kernel-rfc-v2`

### Kernel Configuration
```
make defconfig   # should produce a functional .config file
make menuconfig  # once the menu opens, load the generated .config file
```
Apply the following changes:
Device Drivers -> PCI Support -> CXL Devices Support -> Y (also include all submenu options)
Don't forget to save the configuration to `.config` before you exit!
After, I see this for egrep "CXL":
```
ubuntu@ubuntu-x86:~/vfio-cxl-l1-kernel-rfc-v2$ egrep "CXL" ./.config
CONFIG_CXL_BUS=y
CONFIG_CXL_PCI=y
CONFIG_CXL_MEM_RAW_COMMANDS=y
CONFIG_CXL_ACPI=y
CONFIG_CXL_MEM=y
CONFIG_CXL_FEATURES=y
CONFIG_CXL_PORT=y
CONFIG_CXL_SUSPEND=y
CONFIG_CXL_REGION=y
CONFIG_CXL_REGION_INVALIDATION_TEST=y
# CONFIG_CXL_PMU is not set
```
Important to note that `make`ing the kernel can use a lot of memory if the compilation
is parallel and uses debug symbols; I run with 8GB memory on the VM and compile with 
`make -j 4` (because using 8 jobs crashed). The more jobs, the more memory... If you get an error
message like `gcc: fatal error: Killed signal terminated program cc1` and your machine
crashes, you might not have enough memory. You should either increase the memory allotted
to the VM or reduce the number of jobs. To recover cleanly from this crash, start up the 
VM again, navigate to the cloned kernel repo directory, and run:
```
$ cp .config /tmp/
$ make mrproper
$ cp /tmp/.config .
$ make oldconfig
$ make -j <n>
```
If you don't recover like this, you may run into strange errors.
NOTE TO SELF: after building properly, if updating doesn't work, I skipped changing the ABI
number at `<kernel_source_working_directory>/debian.master/changelog`
Then `sudo make install modules_install`
NOTE TO SELF: got the following errors here, and skipped them for now...
```
ubuntu@ubuntu-x86:~/vfio-cxl-l1-kernel-rfc-v2$ sudo make install modules_install
  INSTALL /boot
run-parts: executing /etc/kernel/postinst.d/dkms 6.18.0-rc2-00062-gea15bcc34658 /boot/vmlinuz-6.18.0-rc2-00062-gea15bcc34658
 * dkms: autoinstall for kernel 6.18.0-rc2-00062-gea15bcc34658 was skipped since the kernel headers for this kernel do not seem to be installed
run-parts: executing /etc/kernel/postinst.d/initramfs-tools 6.18.0-rc2-00062-gea15bcc34658 /boot/vmlinuz-6.18.0-rc2-00062-gea15bcc34658
update-initramfs: Generating /boot/initrd.img-6.18.0-rc2-00062-gea15bcc34658
W: missing /lib/modules/6.18.0-rc2-00062-gea15bcc34658
W: Ensure all necessary drivers are built into the linux image!
depmod: ERROR: could not open directory /lib/modules/6.18.0-rc2-00062-gea15bcc34658: No such file or directory
depmod: FATAL: could not search modules: No such file or directory
W: Can't find modules.builtin.modinfo (for locating built-in drivers' firmware, supported in Linux >=5.2)
cat: /var/tmp/mkinitramfs_hgzyBn/lib/modules/6.18.0-rc2-00062-gea15bcc34658/modules.builtin: No such file or directory
depmod: WARNING: could not open modules.order at /var/tmp/mkinitramfs_hgzyBn/lib/modules/6.18.0-rc2-00062-gea15bcc34658: No such file or directory
depmod: WARNING: could not open modules.builtin at /var/tmp/mkinitramfs_hgzyBn/lib/modules/6.18.0-rc2-00062-gea15bcc34658: No such file or directory
depmod: WARNING: could not open modules.builtin.modinfo at /var/tmp/mkinitramfs_hgzyBn/lib/modules/6.18.0-rc2-00062-gea15bcc34658: No such file or directory
```
Then `sudo update-grub`
NOTE TO SELF: got the following output, notice the warning that might indicate future problems
```
Sourcing file `/etc/default/grub'
Sourcing file `/etc/default/grub.d/50-cloudimg-settings.cfg'
Generating grub configuration file ...
Found linux image: /boot/vmlinuz-6.18.0-rc2-00062-gea15bcc34658
Found initrd image: /boot/initrd.img-6.18.0-rc2-00062-gea15bcc34658
Found linux image: /boot/vmlinuz-6.8.0-117-generic
Found initrd image: /boot/initrd.img-6.8.0-117-generic
Warning: os-prober will not be executed to detect other bootable partitions.
Systems on them will not be added to the GRUB boot configuration.
Check GRUB_DISABLE_OS_PROBER documentation entry.
Adding boot menu entry for UEFI Firmware Settings ...
done
```
We are currently still on the old kernel:
```
$ uname -a
Linux ubuntu-x86 6.8.0-117-generic #117-Ubuntu SMP PREEMPT_DYNAMIC Tue May  5 19:26:24 UTC 2026 x86_64 x86_64 x86_64 GNU/Linux
```
Let's restart the VM and see if it loads the new kernel. Note that you should completely shut it down, and then start the VM back up instead
of something like `sudo reboot`
And now when we load back up, we're on the new kernel:
```
$ uname -a
Linux ubuntu-x86 6.18.0-rc2-00062-gea15bcc34658 #1 SMP PREEMPT_DYNAMIC Fri Jun 12 15:11:32 UTC 2026 x86_64 x86_64 x86_64 GNU/Linux
```
