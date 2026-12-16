# QMP cxl-accel Integration

## Overview
The current implementation of a CXL Type-2 QEMU device `cxl-accel` covers only 
the receiving half of D2H and H2D accesses. To test our socket logic, we require
a method of initiating remote requests. This is currently done with `qmp` (QEMU 
Machine Procotol), which allows the user to send JSON-based requests to QEMU 
devices. Since this is only for testing purposes, we create a `cxl-accel-test` device
that mirrors the production `cxl-accel`. The only change are the following QMP
hooks:
- `x-cxl-accel-len <num_bytes>`: sets the device's payload length `len` to `num_bytes`. This
*must* precede any transaction (read/write/seed), so that the device is aware of how much
memory to use
- `x-cxl-accel-seed <offset>`: writes `len` bytes to the device's local address space, starting 
at `offset`. The buffer is filled with a known, address-dependent fill byte, namely `0x42 ^ offset`.
- `x-cxl-accel-read <offset>`: initiates a remote read of `len` bytes at peer's address
`offset`.
- `x-cxl-accel-write <offset>`: initiates a remote write of `len` bytes at peer's address
`offset`. Uses the same fill byte scheme as `x-cxl-accel-seed`
- `x-cxl-accel-last-request-tag`: returns the unique tag associated with the most recent
read or write request
- `x-cxl-accel-completion-query-tag <tag>`: sets the device's `query_tag` to `tag`. This *must*
precede any call to `x-cxl-accel-completion-status` or `x-cxl-accel-completion-first8`, since
this tells the device which transaction to look at.
- `x-cxl-accel-completion-status`: returns the status indicator from the completion associated
with `query_tag`
- `x-cxl-accel-completion-first8`: returns the first eight bytes from the completion associated
with `query_tag`. Returns 0 if `query_tag` is a write-completion
- `x-cxl-accel-release-tag <tag_to_free>`: marks the request associated with `tag_to_free` in
the device's outstanding request table as available. Subsequent reads/writes may reuse this tag,
so ensure the original response is processed before calling this.
- `x-cxl-accel-verify <offset>`: reads `len` bytes from the device's local address space, starting at
`offset`. This *must* precede any call to `x-cxl-accel-verify-first8`
- `x-cxl-accel-verify-first8`: returns the first eight bytes corresponding to the most recent call of
`x-cxl-accel-verify`

## Prerequisites
Build QEMU as described in the [README](../README.md) (`scripts/host/prepare-host.sh`). After changing
its source, rebuild it from the root of this repository:
```bash
make -C qemu/build -j 10
```
You may get error messages about unused functions or variables in `cxl_type2.c`. If this halts the build,
run `./config.status --disable-werror` in `qemu/build` and retry the above block.

## Test Procedure
1.) Launch the device and host VMs with the provided scripts:
```bash
scripts/host/start-host.sh --debug
scripts/host/start-device.sh --debug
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
`qmp` shell, seed eight bytes on the device starting at offset `0x0c`.
```bash
qom-set path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-len value=8
qom-set path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-seed value=12
```
The byte used to fill the buffer will be `(0x42 ^ 12) = 0x4e`.

From the device shell, set the read length and initiate the read request:
```bash
qom-set path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-len value=8
qom-set path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-read value=12
```
This transaction is associated with a given tag. Find out which tag was allocated
and instruct `qmp` to find the response for the provided tag:
```bash
qom-get path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-last-request-tag
{"return": 1}
qom-set path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-completion-query-tag value=1
```
With the query tag set, print the read completion data:
```bash
qom-get path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-completion-first8
{"return": 5642533481369980494} # 0x4e4e4e4e4e4e4e4e
qom-get path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-completion-status
{"return": 0} # STATUS_OK
```
You can also look at the log files instead of querying the completion data directly.

5.) Test a D2H write

Testing a remote write is similar. From the device's shell:
```bash
qom-set path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-len value=8
qom-set path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-write-line value=100
```
Similar to the read case, this writes `(0x42 ^ 100) = 0x26` to local address `0x64`.
In the host's shell:
```bash
qom-set path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-verify value=100
qom-get path=/machine/peripheral/cxl-accel0 property=x-cxl-accel-verify-first8
{"return": 2748926567846913574} # 0x2626262626262626
```
These commands must be done in order. `x-cxl-accel-verify` executes the local
read, while `x-cxl-accel-verify-first8` returns the bytes to the user. The reason
for having separate instructions is that `qmp` commands can either take in an argument
(`qom-set`) or return a value (`qom-get`), but not both. Log messages can also be tailed,
just like with the read case.

## Build Integration
This is effectively what the new `cxl-type2-read-write-test.c` test does. Integration
with the existing `qtests` is already done. QEMU only builds these tests for its x86 target, whichever architecture
the VMs use. If `qemu/build` doesn't have that target, configure a separate build directory with
`--target-list=x86_64-softmmu`. To execute the new tests, run the following from the QEMU build directory:
```bash
meson setup --reconfigure
meson test qtest-x86_64/cxl-type2-read-write-test
```
which should pass.
