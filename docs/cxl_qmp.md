# QMP cxl-accel Integration

## Overview
The current implementation of a CXL Type-2 QEMU device `cxl-accel` covers only 
the receiving half of D2H and H2D accesses. To test our socket logic, we require
a method of initiating remote requests. This is currently done with `qmp` (QEMU 
Machine Procotol), which allows the user to send JSON-based requests to QEMU 
devices. Since this is only for testing purposes, we create a `cxl-accel-test` device
that mirrors the production `cxl-accel`. The only change are the following QMP
hooks:
- `x-cxl-accel-seed-line <line_idx>`: directs the device to fill cache line `line_idx` with a fixed
byte pattern (0x42)
- `x-cxl-accel-read-line <line_idx>`: initiates a remote read to peer's cache line
- `x-cxl-accel-write-line <line_idx>`: initiates a remote write to peer's cache line with fixed 
byte pattern (0x42)
- `x-cxl-accel-last-completion-status`: returns the status indicator from the last completion
STATUS_OK = 0
- `x-cxl-accel-last-completion-first8`: returns the first eight bytes from the last read completion
- `x-cxl-accel-verify-line <line_idx>`: reads cache line `line_idx` from **local** memory. Stores
the first eight bytes into the `CXLAccelTestDev` device to be read later
- `x-cxl-accel-verify-line-first8`: returns the first eight bytes of a local read. Must be preceded
by `x-cxl-accel-verify-line`

## Prerequisites
Make sure you have the latest changes on `socket_impl`. From the root of the `qemu`
submodule, run:
```bash
git checkout socket_impl
git pull
cd build
make -j 10
```
You may get error messages about unused functions or variables in `cxl_type2.c`. If this halts the build,
run `../configure --target-list=x86_64-softmmu --disable-werror` and retry the above block.

## Test Procedure
1.) Launch the device and host VMs with the provided scripts:
```bash
cd ../../scripts
./start-host.sh --debug
./start-device.sh --debug
```
The `--debug` flag has two purposes. It opens a socket for QMP to communicate with the 
device at `/tmp/cxl-accel-${USER}-(host|device)-qmp.sock`. It also opens a log file
for the user to read the trace events as a transaction occurs. Logs will be written 
to `/tmp/cxl-(host|device)-${USER}.log`.

2.) (Optional) Open the log files in separate windows to observe trace output
```bash
tail -f /tmp/cxl-host-${USER}.log
tail -f /tmp/cxl-device-${USER}.log
```
You should be able to see the connection negotation (host starts server socket, device
tries to connect).

3.) Start the QMP shell
```bash
cd qemu/scripts
qmp/qmp-shell /tmp/cxl-accel-${USER}-host.qmp.sock
qmp/qmp-shell /tmp/cxl-accel-${USER}-device.qmp.sock
```

4.) Test a D2H read

With respect to remote accesses, there is currently no difference between D2H and H2D
reads. We can just test D2H accesses without loss of generality. Inside the host's
`qmp` shell, seed an arbitrary cache line:
```bash
qom-set path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-seed-line value=12
```
Initiate the read request from the device's shell:
```bash
qom-set path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-read-line value=12
```
Query the read completion data:
```bash
<<<<<<< HEAD
qom-get path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-last-completion-first8
{"return": 4774451407313060418} # 0x4242424242424242
qom-get path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-last-completion-status
=======
qom-get path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-last-request-tag
{"return": 1}
qom-set path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-completion-query-tag value=1
```
With the query tag set, print the read completion data:
```bash
qom-get path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-completion-first8
{"return": 5642533481369980494} # 0x4e4e4e4e4e4e4e4e
qom-get path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-completion-status
>>>>>>> frame_fixes
{"return": 0} # STATUS_OK
```
You can also look at the log files instead of querying the completion data directly.

5.) Test a D2H write

Testing a remote write is similar. From the device's shell:
```bash
qom-set path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-write-line value=23
```
In the host's shell:
```bash
qom-set path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-verify-line value=23
qom-get path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-verify-line-first8
{"return": 4774451407313060418} # 0x4242424242424242
```
These commands must be done in order. `x-cxl-accel-verify-line` executes the local
read, while `x-cxl-accel-verify-line-first8` returns the bytes to the user. The reason
for having separate instructions is that `qmp` commands either take in an argument
(`qom-set`) or return a value (`qom-get`), but not both. Log messages can also be tailed,
just like with the read case.

## Build Integration
This is effectively what the new `cxl-type2-read-write-test.c` test does. Integration
with the existing `qtests` is already done. To execute the new tests, run the following
from the QEMU build directory:
```bash
meson setup --reconfigure
meson test qtest-x86_64/cxl-type2-read-write-test
```
which should pass.
