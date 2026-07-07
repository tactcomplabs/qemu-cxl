# CXL Type-2 QEMU Testing Reproduction Guide

### Notes on Colby's guide
- Following Colby's guide. Some caveats or missed steps below
- I just used Colby's config. Couldn't reproduce it with the steps listed
- After `qemu-nbd` and `mount`, need to run `sudo growpart /dev/nbd0 1` and `sudo resize2fs /dev/nbd0p1`
to expand the room for the modules to be installed there
- `sudo apt update` before installing L1 prereqs
- Also edited `/etc/default/grub` to include `vfio_iommu_type1.allow_unsafe_interrupts=1` in `GRUB_CMDLINE_LINUX_DEFAULT` before 
`sudo grub-update`, restarting L1 to update memlock limit
- Resizing L1 disk to 48G to leave some more room for L2 disk and stuff. L2 disk was set to 18G
- Had to run `sudo modprobe nbd` on L1 to be able to mount L2 disk for module install
- Also had to run `sudo apt-get update` and `sudo apt-get install libslirp-dev` before booting L2 guest
- L1 invocation:
```
<qemu_host_dir>/build/qemu-system-x86_64 \
  -machine q35,cxl=on \
  -m 8G,maxmem=16G \
  -smp 8 \
  -cpu host \
  -accel kvm,kernel-irqchip=split \
  -kernel $KERNEL_IMAGE \
  -append "root=/dev/vda1 console=ttyS0 intel_iommu=on iommu=pt kvm-intel.nested=1" \
  -drive id=disk0,file=$L1_IMAGE,if=none \
  -device virtio-blk-pci,drive=disk0,bootindex=1,bus=pcie.0 \
  -object memory-backend-ram,id=cxl-mem0,share=on,size=256M \
  -object memory-backend-ram,id=cxl-lsa0,size=1M \
  -device pxb-cxl,bus_nr=52,bus=pcie.0,id=cxl.1 \
  -device cxl-rp,port=0,bus=cxl.1,id=root_port0,chassis=0,slot=2 \
  -device cxl-accel,bus=root_port0,memdev=cxl-mem0,lsa=cxl-lsa0,id=cxl-accel0 \
  -M cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=4G \
  -device virtio-net-pci,netdev=net0,bus=pcie.0 \
  -netdev user,id=net0,hostfwd=tcp::<port_number>-:22 \
  -device intel-iommu,intremap=on,caching-mode=on \
  -nographic
```
- L2 invocation:
```
qemu-system-x86_64 \
-enable-kvm \
-machine q35,cxl=on \
-m 4G \
-smp 4 \
-cpu host \
-kernel /home/ubuntu/linux-l2/arch/x86/boot/bzImage \
-append "root=/dev/vda1 console=ttyS0" \
-device pxb-cxl,bus_nr=12,bus=pcie.0,id=cxl.1 \
-device cxl-rp,port=0,bus=cxl.1,id=root_port13,chassis=0,slot=2 \
-device vfio-pci,bus=root_port13,host=0000:35:00.0 \
-device virtio-blk-pci,drive=disk0,bootindex=1,bus=pcie.0 \
-drive id=disk0,file=/home/ubuntu/l2-disk.qcow2,if=none \
-netdev user,id=net0 \
-M cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size=4G \
-drive file=/home/ubuntu/cidata.iso,media=cdrom,if=none,id=cdrom0 \
-device virtio-blk-pci,drive=cdrom0,bus=pcie.0 \
-nographic
```
- In L2 kernel config, applied the following on top of Zhi's `config.l2`:
```
scripts/config --enable CONFIG_DM_MULTIPATH
scripts/config --enable CONFIG_NLS_ISO8859_1
```
- Note that I had to boot L2 without custom kernel (and without some cxl options that gave errors)
to login properly, then shutdown and reapply custom kernel and cxl switches.
- After this, `dmesg` shows the `cxl-accel` output shown in the demo video but I see the following on L2:
```
$ sudo lspci -s 0d:00.0 -vvv
0d:00.0 Memory controller [0503]: Intel Corporation Device 0d94 (rev 01) (prog-if 10)
	Subsystem: Red Hat, Inc. Device 1100
	Physical Slot: 2
	Control: I/O+ Mem+ BusMaster- SpecCycle- MemWINV- VGASnoop- ParErr- Stepping- SERR+ FastB2B- DisINTx-
	Status: Cap+ 66MHz- UDF- FastB2B- ParErr- DEVSEL=fast >TAbort- <TAbort- <MAbort- >SERR- <PERR- INTx-
	Region 0: Memory at fe800000 (64-bit, non-prefetchable) [size=64K]
	Region 2: Memory at fe810000 (64-bit, non-prefetchable) [size=4K]
	Region 4: Memory at fe811000 (32-bit, non-prefetchable) [size=4K]
	Capabilities: [40] MSI-X: Enable- Count=6 Masked-
		Vector table: BAR=4 offset=00000000
		PBA: BAR=4 offset=00000800
	Capabilities: [80] Express (v2) Endpoint, MSI 00
		DevCap:	MaxPayload 128 bytes, PhantFunc 0, Latency L0s <64ns, L1 <1us
			ExtTag- AttnBtn- AttnInd- PwrInd- RBE+ FLReset- SlotPowerLimit 0W
		DevCtl:	CorrErr+ NonFatalErr+ FatalErr+ UnsupReq+
			RlxdOrd- ExtTag- PhantFunc- AuxPwr- NoSnoop-
			MaxPayload 128 bytes, MaxReadReq 128 bytes
		DevSta:	CorrErr- NonFatalErr- FatalErr- UnsupReq- AuxPwr- TransPend-
		LnkCap:	Port #0, Speed 2.5GT/s, Width x1, ASPM L0s, Exit Latency L0s <64ns
			ClockPM- Surprise- LLActRep- BwNot- ASPMOptComp-
		LnkCtl:	ASPM Disabled; RCB 64 bytes, Disabled- CommClk-
			ExtSynch- ClockPM- AutWidDis- BWInt- AutBWInt-
		LnkSta:	Speed 2.5GT/s, Width x1
			TrErr- Train- SlotClk- DLActive- BWMgmt- ABWMgmt-
		DevCap2: Completion Timeout: Not Supported, TimeoutDis- NROPrPrP- LTR-
			 10BitTagComp- 10BitTagReq- OBFF Not Supported, ExtFmt+ EETLPPrefix+, MaxEETLPPrefixes 4
			 EmergencyPowerReduction Not Supported, EmergencyPowerReductionInit-
			 FRS- TPHComp- ExtTPHComp-
			 AtomicOpsCap: 32bit- 64bit- 128bitCAS-
		DevCtl2: Completion Timeout: 50us to 50ms, TimeoutDis- LTR- 10BitTagReq- OBFF Disabled,
			 AtomicOpsCtl: ReqEn-
		LnkCtl2: Target Link Speed: 2.5GT/s, EnterCompliance- SpeedDis-
			 Transmit Margin: Normal Operating Range, EnterModifiedCompliance- ComplianceSOS-
			 Compliance Preset/De-emphasis: -6dB de-emphasis, 0dB preshoot
		LnkSta2: Current De-emphasis Level: -6dB, EqualizationComplete- EqualizationPhase1-
			 EqualizationPhase2- EqualizationPhase3- LinkEqualizationRequest-
			 Retimer- 2Retimers- CrosslinkRes: unsupported
	Capabilities: [100 v1] Designated Vendor-Specific: Vendor=1e98 ID=0000 Rev=1 Len=56: CXL
		CXLCap:	Cache- IO+ Mem+ Mem HW Init+ HDMCount 1 Viral-
		CXLCtl:	Cache- IO+ Mem+ Cache SF Cov 0 Cache SF Gran 0 Cache Clean- Viral-
		CXLSta:	Viral-
		CXLSta2:	ResetComplete+ ResetError- PMComplete-
		Cache Size Not Reported
		Range1: 0000000000000000-000000000fffffff
			Valid+ Active+ Type=CDAT Class=CDAT interleave=0 timeout=1s
		Range2: 0000000000000000-ffffffffffffffff
			Valid- Active- Type=Volatile Class=DRAM interleave=0 timeout=1s
	Capabilities: [138 v1] Designated Vendor-Specific: Vendor=1e98 ID=0008 Rev=0 Len=36: CXL
		Block1: BIR: bar0, ID: component registers, offset: 0000000000000000
		Block2: BIR: bar2, ID: CXL device registers, offset: 0000000000000000
	Capabilities: [15c v1] Designated Vendor-Specific: Vendor=1e98 ID=0005 Rev=0 Len=16: CXL
		GPF Phase 2 Duration: 3s
		GPF Phase 2 Power: 51mW
	Capabilities: [16c v1] Designated Vendor-Specific: Vendor=1e98 ID=0007 Rev=1 Len=20: CXL
		FBCap:	Cache- IO+ Mem+ 68BFlit+ MltLogDev-
		FBCtl:	Cache- IO+ Mem- SynHdrByp- DrftBuf- 68BFlit- MltLogDev- RCD- Retimer1- Retimer2-
		FBSta:	Cache- IO+ Mem+ SynHdrByp- DrftBuf- 68BFlit+ MltLogDev-
		FBModTS:	Received FB Data: 0000ef
	Capabilities: [190 v1] Data Object Exchange
		DOECap: IntSup+
			Interrupt Message Number 000
		DOECtl: IntEn-
		DOESta: Busy- IntSta- Error- ObjectReady-
	Capabilities: [200 v2] Advanced Error Reporting
		UESta:	DLP- SDES- TLP- FCP- CmpltTO- CmpltAbrt- UnxCmplt- RxOF- MalfTLP- ECRC- UnsupReq- ACSViol-
		UEMsk:	DLP- SDES- TLP- FCP- CmpltTO- CmpltAbrt- UnxCmplt- RxOF- MalfTLP- ECRC- UnsupReq- ACSViol-
		UESvrt:	DLP+ SDES+ TLP- FCP+ CmpltTO- CmpltAbrt- UnxCmplt- RxOF+ MalfTLP+ ECRC- UnsupReq- ACSViol-
		CESta:	RxErr- BadTLP- BadDLLP- Rollover- Timeout- AdvNonFatalErr-
		CEMsk:	RxErr- BadTLP- BadDLLP- Rollover- Timeout- AdvNonFatalErr+
		AERCap:	First Error Pointer: 00, ECRCGenCap+ ECRCGenEn- ECRCChkCap+ ECRCChkEn-
			MultHdrRecCap- MultHdrRecEn- TLPPfxPres- HdrLogCap-
		HeaderLog: 00000000 00000000 00000000 00000000
	Kernel driver in use: cxl-accel
	Kernel modules: accel

$ cxl list
libcxl: __sysfs_device_parse: mem0: add_dev() failed
[
  {
    "region":"region0",
    "resource":6710886400,
    "size":268435456,
    "type":"ram",
    "interleave_ways":1,
    "interleave_granularity":256,
    "decode_state":"commit"
  }
]
```

### Repeating with Newer Implementations
- The other steps appeared to work (CXL devices are visible), but they are outdated implementations and 
there is still a `mem0` error that hasn't been addressed
- Use newer nvidia repos for qemu build and kernel build (not sure if there are differences, rfcv2 had two different qemu branches and kernels)
- Config changes:
```
$ grep -i "cxl" .config
CONFIG_PCI_CXL=y
CONFIG_CXL_BUS=y
CONFIG_CXL_PCI=y
# CONFIG_CXL_MEM_RAW_COMMANDS is not set
CONFIG_CXL_ACPI=y
CONFIG_CXL_MEM=y
# CONFIG_CXL_FEATURES is not set
CONFIG_CXL_PORT=y
CONFIG_CXL_SUSPEND=y
CONFIG_CXL_REGION=y
# CONFIG_CXL_REGION_INVALIDATION_TEST is not set
CONFIG_VFIO_CXL_CORE=y
# CONFIG_CXL_PMU is not set

$ grep -i "vfio" .config
CONFIG_VFIO=y
CONFIG_VFIO_GROUP=y
CONFIG_VFIO_CONTAINER=y
CONFIG_VFIO_IOMMU_TYPE1=y
# CONFIG_VFIO_NOIOMMU is not set
CONFIG_VFIO_VIRQFD=y
# CONFIG_VFIO_DEBUGFS is not set
# VFIO support for PCI devices
CONFIG_VFIO_PCI_CORE=y
CONFIG_VFIO_PCI_INTX=y
CONFIG_VFIO_PCI=y
# CONFIG_VFIO_PCI_VGA is not set
CONFIG_VFIO_PCI_IGD=y
# CONFIG_VIRTIO_VFIO_PCI is not set
CONFIG_VFIO_CXL_CORE=y
# end of VFIO support for PCI devices
```

### Earlier Steps that Didn't Work (just in case)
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
