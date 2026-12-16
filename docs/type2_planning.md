# Planning for CXL Type 2 Device QEMU Implementation

> Tracks QEMU submodule `main` at `e35d214`.
> File:line references below are into that tree (`qemu/`); re-check them if the submodule
> pointer moves.

## Current Implementation Status
- `cxl-accel` (`hw/mem/cxl_type2.c`) is a QOM subclass of `cxl-type3`. It reuses Type 3's
  register/CDAT/DOE/memdev machinery but builds its own DVSECs (`build_dvsecs`, :109) advertising
  `cxl.cache | cxl.io | cxl.mem`, and has its own realize/exit/reset.
- **MMIO forwarding is implemented, in both directions.** Guest CXL.mem accesses are dispatched
  through a pair of class hooks, `CXLType3Class::read/write`
  (`include/hw/cxl/cxl_device.h:386`), which `cxl_read_cfmws()/cxl_write_cfmws()` call instead of
  `cxl_type3_read/write` directly (`hw/cxl/cxl-host.c:233,249`). Type 3 installs its old
  local-backend handlers. `cxl-accel` installs `cxl_accel_mmio_read/write` (`cxl_type2.c:2051-2052`),
  which forward each access to the peer and block until it answers.
- **The memdev stays.** Each side's HostMemoryBackend is *not* what that side's guest sees. It is
  the memory the *peer* reads and writes. The memdev does two jobs: it backs peer requests
  (`cxl_accel_read_mem/write_mem`, :656/:672), and it sizes this side's own DVSEC ranges and HDM
  decoder, and so its own CXL window. See "Memory sizing" below.
- **Local access to the memdev via BAR 5.** `cxl_accel_realize` (`cxl_type2.c:1801-1841`) exposes
  the local backend to the guest as a 32-bit prefetchable BAR 5 (`local_bar_mr`, an alias of the
  backend's `MemoryRegion`, so it doesn't collide with the CFMW window that routes to the peer).
  A 32-bit BAR is used because BAR 5 has no room for a 64-bit pair (BAR 6 is the ROM slot). The
  size is clipped to at most 2 GiB and rounded down to a power of two, with a warning if that
  differs from the backend size. In practice the memdev is limited to 512 MiB: SeaBIOS must place
  the BAR below 4 GiB, and with 8G guests only about 748 MiB of that is left for PCI, so a 1 GiB
  BAR fails with "PCI: out of 32bit address space" and the VM hangs before the kernel starts.
  `cxl_mem_size_check` in `scripts/host/vm-env.sh` rejects larger sizes. Rejected peer accesses are traced by `cxl_accel_dpa_reject`
  (`no-backend`/`oob`/`straddle`).
- **The transport is implemented:** Unix `SOCK_STREAM`, host = server, device = client, with a
  dedicated IOThread per device. Framing, tagging, concurrent outstanding requests, peer
  disconnect/reconnect, a per-connection memsize handshake, and a request watchdog all work and
  are covered by qtests.
- Open question from Dawson: are any other Type 2 registers or tables missing?

## Expected Structure
- If possible, use full CXL Type 2 driver built into kernel
- Type 2 device implementation handles IPC
- Spawn two separate QEMU guests, each with a Type 2 device exposing the other's address space
- Start without QEMU cache emulation, which is only provided in a plugin; skip bias implementation
  as long as caches are not being emulated
- Without caches, implementation can be symmetrical. The *transport* is symmetric (either side can
  initiate). Only connection setup and who starts the memsize handshake depend on the role.

## Background on Pipes/Sockets/IPC in QEMU
- Anonymous pipes require processes to have a common parent, and the two QEMU instances probably won't in this case, so not the best option
- Named pipes (mkfifo) don't require that. QEMU already has a chardev pipe backend (chardev/char-pipe.c:121-154) but these are generally used for connecting a host pipe to an emulated chardev, so probably doesn't fit for our purposes
- Full duplex needs two FIFOs (one per direction) since each is unidirectional, versus one fd for a Unix domain socket. Since we will have a peer-to-peer connection where both QEMU instances need to be able to send requests and service the other's requests, each FIFO must carry both request and response messages in that direction, demuxed by a transaction ID in a fixed-size header (pipes have no message boundaries, this framing requirement is identical for a SOCK_STREAM unix sockets too; unsure about SOCK_SEQPACKET).
- Sockets offer listen()/accept()/connect() semantics and a cleaner peer-crash signal (ECONNRESET vs. a FIFO's EOF/EPIPE). These are implementable by hand for FIFOs but not included
- **Decision:** `AF_UNIX`/`SOCK_STREAM` with explicit framing (below). `hw/remote/proxy.c`'s
  existing transport was considered and rejected. It sends and then receives on the calling
  thread, which is strictly master/slave and deadlocks on a symmetric link (see the comment at
  `cxl_type2.c:1201-1214`).

## Background on QEMU (KVM) Threading and IOThreads
- The BQL is `qemu_global_mutex`, wrapped by `qemu_mutex_lock_iothread()`/`qemu_mutex_unlock_iothread()` (`softmmu/cpus.c:68,493-507`, declared `include/qemu/main-loop.h:263,327-344`). The header comment calls it "the coarsest lock in QEMU" and warns that holding it blocks the main loop's timers/BHs/chardev callbacks.
- Each vCPU runs its own thread (softmmu/cpus.c, qemu_kvm_cpu_thread_fn). In kvm_cpu_exec() (accel/kvm/kvm-all.c:2953), BQL is dropped once at kvm-all.c:2965 before entering the KVM_RUN loop (kvm-all.c:2992).
- KVM_EXIT_MMIO/KVM_EXIT_IO (kvm-all.c:3029-3048) are dispatched to address_space_rw() "outside BQL", and memory_region_dispatch_read/write (softmmu/memory.c:1457,1507) take no BQL themselves.
- **Correction to earlier notes:** that does *not* mean our callback runs without the BQL.
  `address_space_rw` → `flatview_{read,write}_continue` → `prepare_mmio_access()`
  (`softmmu/physmem.c:2612-2625`) takes the BQL for every non-RAM region if the caller doesn't
  already hold it. So the forwarding callback is **always entered holding the BQL**, whether
  from a KVM vCPU, a TCG vCPU, or the main thread (qtest, HMP `x`/`xp`, gdbstub). The callback
  therefore checks `qemu_mutex_iothread_locked()` and drops the BQL around its wait
  (`cxl_type2.c:1274-1306`). Holding it across a peer round trip would stall the main loop and
  every other vCPU that needs the BQL.
- Other vCPUs inside KVM_RUN keep running guest code while one vCPU is parked waiting on the peer.
  Concurrent accesses from multiple vCPUs are possible: once the BQL is dropped, several vCPUs can be
  inside the forwarding path at once. The CFMW `MemoryRegion` is owned by the machine, not a
  `DeviceState`, so the memory-reentrancy guard never engages either.
- IOThread/AioContext (include/sysemu/iothread.h, iothread.c) is an event loop on its own thread,
  independent of the BQL. `aio_set_fd_handler`, `aio_bh_new`, and `aio_timer_new` bind callbacks
  to a specific `AioContext`, and they run on that IOThread. This is how the device gets a thread
  that is guaranteed never to be the one blocked on a peer round trip. (`AIO_WAIT_WHILE` turned
  out not to be needed: waiters block on a `QemuEvent`, see below. The only aio-wait helper used
  is `aio_wait_bh_oneshot`, for teardown.)
- **Correction to earlier notes:** `msix_notify` must *not* be called from the IOThread. It takes
  no lock itself, but it reads the MSI-X table and PBA, which guest config/BAR writes change under
  the BQL. The link-status interrupt (§9) is raised from a main-loop BH instead.
- QemuEvent (include/qemu/thread.h) is the primitive that hands "response arrived" from the IOThread to the blocked requester.

## Implemented Design

### 1. Topology and roles
Two QEMU instances, each with one `cxl-accel`, connected by one Unix socket. Device properties
(`cxl_type2.c:208-220`):

| Property | Meaning |
|---|---|
| `socket-path` | Required. Path of the Unix socket. |
| `socket-role` | Required. `host` → bind/listen/accept (server). `device` → connect (client). |
| `iothread` | Optional link to an `-object iothread`. If absent, realize creates a private one named `cxl-accel-iothread-<id>`. |

Roles matter only for connection setup, reconnect, and who starts the memsize handshake. Once the
link is up, either side can initiate reads/writes and must service the other's.

### 2. Wire protocol (`include/hw/cxl/cxl_device.h:397-449`)
A fixed 15-byte packed header, followed by an optional payload (max 64 KiB):

```
uint8  opcode       OP_READ(0) / OP_WRITE(1) / OP_COMPLETION(2) / OP_SPECIAL(3)
uint8  tag          1..255; 0 is CXL_ACCEL_TAG_INVALID. Echoed in the completion.
uint8  status       completion only: OK / ERR_OOB / ERR_IO / ERR_CONN
uint64 offset       DPA byte offset into the *receiver's* memdev
uint32 payload_len  size of the operation (see below for whether bytes follow)
```

| Opcode | Bytes after header | `payload_len` means |
|---|---|---|
| `OP_READ` | none | bytes requested (must be 1..64K) |
| `OP_WRITE` | `payload_len` | bytes to write (must be 1..64K) |
| `OP_COMPLETION` | `payload_len` (0 for a write ack or error) | result length |
| `OP_SPECIAL` | exactly 8 | sender's local `mem_size` (memsize handshake only; the completion carries the receiver's) |

`cxl_accel_frame_ready` (:533) validates headers. Any malformed frame, unknown opcode, oversized
frame, or rx-buffer overflow tears down the connection rather than trying to resync the stream.
Host and guest are both assumed little-endian and no byte swapping is done.

`STATUS_ERR_OOB` is defined but never sent: the responder reports every failed access, including
out-of-bounds ones, as `STATUS_ERR_IO`. `STATUS_ERR_CONN` never goes on the wire. It is set
locally when a request is failed by a disconnect or by the watchdog.

### 3. MMIO forwarding path (outbound)
`cxl_accel_mmio_access` (:1215) runs on whichever thread dispatched the access, with the BQL held:
1. Translate HPA → DPA with the *local* HDM decoder (`cxl_type3_dpa`). Bounds-check against
   `peer_memsize` (0 until the handshake completes, which fails every access).
2. Fail with `MEMTX_ERROR` if there is no peer or no free tag. It never waits for a tag, because
   only completions free them.
3. `cxl_accel_tag_alloc` (:1091, `has_waiter = true`) marks the table entry PENDING, records a
   deadline and `conn_id`, and resets the entry's `QemuEvent`, all under `req_lock`. The reset has
   to happen inside the critical section that publishes PENDING, or it can clobber a concurrent
   `qemu_event_set`.
4. `cxl_accel_queue_tx` (:1056) copies the frame onto `tx_queue` under `tx_lock` and schedules
   `tx_bh`. The caller **never touches the socket**. Only the IOThread calls `send()`, so frames
   can't interleave on the stream.
5. Drop the BQL if held and loop on `qemu_event_wait` while `state == PENDING` (this guards against
   spurious wakeups). Then read status and data, free the tag inline (`req_lock` isn't
   recursive), and reacquire the BQL.

Guest accesses are limited to at most 8 bytes (`cfmws_ops` caps `max_access_size` at 8), so a read
result fits in `CXLAccelOutstandingReq::completion_data` (a `uint64_t`).

### 4. Transport IOThread (inbound and all socket I/O)
Everything that touches the socket, rx state, or fd handlers runs on the device's IOThread
`AioContext` (`ct2d->ctx`), never on the main loop:
- `cxl_accel_read_cb` (:822) accumulates bytes in `rx_buf` and hands each complete frame to
  `cxl_accel_handle_frame` (:695):
  - An `OP_READ`/`OP_WRITE` from the peer is serviced inline against this device's own memdev
    address space (`cxl_accel_dpa_to_as`, :596), and a completion is queued. This never blocks
    and never re-enters the forwarding path: the local memdev is not the CFMW, so no cycle can
    form.
  - `OP_COMPLETION` looks up the tag, fills in status and data, marks it COMPLETE, and calls
    `qemu_event_set`. A handshake completion instead records `peer_memsize` and frees its tag.
  - `OP_SPECIAL` records the peer's size and replies with the local `mem_size` (:792-806).
- `cxl_accel_write_cb` (:923) drains `tx_queue`. The head frame is moved into `tx_inflight`
  before its first `send()`, so a concurrent queue clear can't free a half-sent frame. It also
  finishes an async `connect()` (`SO_ERROR` check) and then calls `cxl_accel_link_up`.
- `tx_bh` (:1022) is the cross-thread kick. Producers push and schedule the BH, and the BH rearms
  handlers and calls `write_cb`.
- `cxl_accel_rearm_socket` (:328) runs only on the IOThread. `aio_set_fd_handler` is thread-safe
  but last-writer-wins, and the handler choice depends on queue state. A connection made by
  realize on the main thread hands its handler setup to the IOThread through `tx_bh`, or through
  a one-shot `cxl_accel_rearm_bh` if the connect is still in progress (`cxl_accel_device_try_connect`,
  :1592).

**Why this doesn't deadlock:** while A's vCPU is parked waiting on B, A's IOThread keeps servicing
B's requests, and vice versa. No thread ever waits on a response while also being responsible for
servicing an inbound request. `bidirectional_reads` exercises exactly this case.

### 5. Locking rules
- `req_lock` guards the outstanding-request table (`cxl_device.h:618`), and `tx_lock` guards
  `tx_queue` (`cxl_device.h:582`). **Lock order: `req_lock` → `tx_lock`.**
- Neither lock may be held across `address_space_*()`, socket I/O, `qemu_event_wait()`, or
  anything that rearms fd handlers.
- `tx_inflight`/`tx_pos`, `rx_buf`/`rx_len`, `sockfd`, and the fd handlers are IOThread-only and
  unlocked.
- `peer_memsize` is written by the IOThread (handshake) and read by vCPU threads, so it is always
  accessed with `qatomic_read/set`.
- vCPU threads read `peer_connected`/`sockfd` without a lock as a fast-path check. A stale read is
  harmless, because a request that races a disconnect is resolved with `ERR_CONN` by the paths
  below.

### 6. Tag lifecycle and failure handling
Tags are 1..255 (`uint8_t`, 0 reserved), cycling FREE → PENDING → COMPLETE → FREE. `has_waiter`
(passed to `tag_alloc`) records whether a thread will block on the entry and free the tag itself.
- **With a waiter (MMIO):** only the requester frees the tag, after reading its result. Resolvers
  mark the entry COMPLETE, never FREE, so the tag can't be reused out from under a waiter that
  hasn't looked yet.
- **Handshake:** nobody reads the result, so whoever resolves it frees the tag immediately
  (`cxl_accel_fail_req`, :365, and the completion handler).
- **Injected test requests:** these have no waiter. They stay COMPLETE so the qtest can poll them,
  until the qtest releases the tag or a device reset reclaims it.

Paths that resolve a PENDING request with `STATUS_ERR_CONN` and wake its waiter:
- **Disconnect** (`cxl_accel_close_peer`, :484): recv/send error, EOF, a bad frame, or a failed
  connect. It invalidates pending requests, clears the tx queue, zeroes `peer_memsize`, and bumps
  `curr_conn_id`. On the device role it also arms the 500 ms reconnect timer (`cxl_accel_arm_reconnect_timer`, :1579). The host
  role keeps `listen_fd` armed and accepts the next client (`cxl_accel_accept`, :1510), rejecting
  a second concurrent client.
- **Watchdog** (`cxl_accel_watchdog_cb`, :1355): a 1 s tick on the IOThread fails requests older
  than `CXL_ACCEL_REQ_TIMEOUT_MS` (5 s). If an expired request belongs to the *current*
  connection, it treats the peer as wedged and drops the link. Waits must be bounded: a vCPU
  parked in the callback is inside an RCU read section, so an unbounded wait would hang every
  `synchronize_rcu()` (device_del, hotplug) and `start_exclusive()`.

**Device reset does not touch the link** (`cxl_accel_reset`, :1416 →
`cxl_accel_reclaim_orphan_tags`, :1403). It only frees COMPLETE entries that have no waiter. The
link is emulation plumbing, not device state: requests in flight are still answered by the peer
(or failed by the watchdog), and the peer's size is still valid. The earlier design cleared rx/tx
state and failed pending requests on every reset. That was harmful in three ways:
- Under a live connection it could cut a frame in half and desync the stream.
- Failing requests early let their tags be reused while stale completions were still on the wire.
- It killed the memsize handshake, since QEMU's startup machine reset runs right after realize.

### 7. Memory sizing and the memsize handshake
Each side's window (DVSEC range sizes, HDM decoder size) comes from its **local** memdev, but
accesses land in the **peer's** memdev. `peer_memsize` lets the forwarding path reject an access
that is inside the local window but past the end of the peer's memory, without a round trip.

The handshake runs **on every connection**. `cxl_accel_link_up` (:1182) is called when a link comes
up: from a synchronous connect in realize or in the reconnect timer, or from an async connect
finishing in `write_cb`. On the device role it calls `cxl_accel_start_handshake` (:1156), which
queues an `OP_SPECIAL` carrying the device's `mem_size`. That frame is always the first one the
device sends on a connection. The host records the payload as its `peer_memsize` and replies with
its own size, which the device records. One round trip teaches both sides.
- The handshake is **non-blocking**. Nothing waits on the reply, because a connection made by the
  reconnect timer comes up on the IOThread, which can't block on its own traffic. Realize no
  longer blocks either.
- **Until the reply lands, `peer_memsize == 0` and forwarded MMIO fails.** A guest won't touch the
  window that early. qtests must wait for `x-cxl-accel-peer-memsize` to be nonzero before issuing
  MMIO.
- `close_peer` zeroes `peer_memsize`, because the next connection may be a different peer
  (e.g. a host QEMU restarted with a different memdev). If the handshake is never answered, the
  watchdog drops the link and the reconnect retries it.

### 8. Lifecycle / teardown
- `cxl_accel_cleanup_socket_state` (:1686) runs teardown on the IOThread via
  `aio_wait_bh_oneshot` (`cxl_accel_quiesce_bh`, :1655) and waits for it. It has to: removing an fd
  handler doesn't wait for an in-flight dispatch, so closing from the main thread could free the
  device under a running callback. After that it frees the BH, events, locks, and the IOThread
  (destroyed if owned, unref'd if user-supplied).
- `cxl_accel_exit` (:2001) stops the transport *before* `ct3_exit()`, because `ct3_exit` destroys
  the memdev address spaces the IOThread may still be servicing.
- The host role unlinks the socket path on teardown.
- Teardown also deletes `link_bh` (§9) after the quiesce, since `close_peer` may have just
  scheduled it.
- Peer-crash reporting through the CXL event log (hw/cxl/cxl-events.c) was considered and not
  done. The guest learns about it from the link status DVSEC instead (§9).

### 9. Guest-visible link status and interrupt
**Why:** a failed forwarded access returns `MEMTX_ERROR`, but `kvm_cpu_exec` ignores the result.
Under KVM, a guest load during a disconnect silently returns stale data and a store is dropped.
The guest needs a way to see the link state, and an interrupt so it doesn't have to poll for it.

**Register:** a vendor-specific DVSEC at config offset `0x1b0`, in the gap between DOE (`0x190`)
and AER (`0x200`). It carries the device's own PCI vendor ID (Intel) and DVSEC ID `0x8000`, so it's
built by hand (`build_link_dvsec`) rather than with `cxl_component_create_dvsec`, which always
stamps the CXL vendor ID. Layout and bit definitions are in `cxl_device.h` (`CXL_ACCEL_LINK_*`):
- Control (`+0x0a`, RW): bit 0 enables the interrupt. Cleared on device reset.
- Status (`+0x0c`, RO): bit 0 CONNECTED, bit 1 READY (handshake done, so MMIO is forwarded),
  bits 31:16 a generation counter bumped on every change. A driver can use the generation to
  catch a down/up flap that happened between two reads.

**Interrupt:** MSI-X vector 6. The vector count went from 6 to 7, because Type 3 uses 0–5 for
the mailbox and event logs.

**Threading:** `cxl_accel_update_link_status` is called wherever `peer_connected` or
`peer_memsize` changes (`close_peer`, `link_up`, `accept`, both handshake paths). It recomputes
the flags, bumps the generation with a cmpxchg (realize can call it from the main thread), and
schedules `link_bh`. `link_bh` is a main-loop BH, so it runs under the BQL, which is what guards
config space and the MSI-X table. It copies the value into config space and calls `msix_notify`
if the interrupt is enabled. Several changes before the BH runs collapse into one interrupt, but
the generation still shows that they happened.

Like the rest of the link, the status survives device reset (see §6).

**Kernel:** `drivers/cxl/accel/native.c` looks the DVSEC up with `pci_find_dvsec_capability`,
requests vector 6 and sets the enable bit. It exposes `link_state` (`down`/`connected`/`ready`)
and `link_generation` in sysfs on the PCI device. The IRQ handler `sysfs_notify`s both, so
userspace can `poll()` them. A device without the DVSEC still binds, just without these
attributes.

### 10. Fidelity/performance caveat
Every guest load/store to the window VM-exits and round-trips over the socket. That's fine for
coarse, driver-mediated accesses and unworkable for arbitrary guest code at memory speed.
Performance is out of scope for this project. With no caches, shadow copies, or bias there is no
need for a doorbell: forwarded accesses take effect on the peer immediately and in order per
connection. This may need revisiting if host CPU caching under KVM becomes relevant.

### 11. Build
In `hw/mem/meson.build`, `cxl_type2.c` builds under `CONFIG_CXL_ACCEL_DEVICE` and the test subclass
`cxl_type2_test.c` under `CONFIG_CXL_ACCEL_DEVICE_TEST`. `tests/qtest/meson.build` adds both
cxl-type2 qtests under `CONFIG_CXL_ACCEL_DEVICE_TEST`.

## Testing

### `cxl-accel-test` subclass (`hw/mem/cxl_type2_test.c`)
A test-only QOM subclass that adds `x-cxl-accel-*` properties, so qtests can drive the transport
without a guest:
- **Injection:** `-len` (stages a length), `-seed`/`-verify` (+`-verify-first8`) to touch local
  memory, and `-read`/`-write` to inject a request to the peer. Injected requests don't block or
  check `peer_memsize`.
- **Observation:** `-last-request-tag`; `-completion-query-tag` then `-completion-status` or
  `-completion-first8`; `-release-tag`; `-peer-connected`; `-peer-memsize` (0 until the
  handshake completes).
- **Link status:** `-link-status` (the published config-space register), `-link-ctrl` (writes
  the enable bit, since qtest has no firmware to map extended config space), and
  `-link-irq-pending` (vector 6's PBA bit; setting it clears it). With no guest, MSI-X stays
  function-masked, so `msix_notify` latches the pending bit, which is what the test checks.
- **MMIO:** `-commit-decoder=<CFMW base>` programs and commits HDM decoder 0 (IW=0, IG=0), so that
  `qtest_readq/writeq` against the CFMW reach the real `cxl_accel_mmio_access` path.

### `tests/qtest/cxl-type2-read-write-test.c`
Two real QEMU processes (host + device) over a real socket. Coverage:
- Single and concurrent read/write round trips.
- Out-of-order completion demux, including 200 in-flight reads resolved in reverse order.
- OOB → `STATUS_ERR_IO`.
- Asymmetric memdev sizes (also asserts each side learned the other's size).
- Simultaneous reads in both directions.
- A user-supplied `iothread`.
- Three MMIO tests through the real forwarding callback:
  - **`d2h_mmio_roundtrip`**: MMIO from the device side.
  - **`h2d_mmio_roundtrip`**: MMIO from the host side. It fails if the host doesn't record the
    size carried in the device's handshake request.
  - **`device_first_mmio`**: the device starts before the host is listening. The link and the
    handshake come up from the reconnect timer, then MMIO runs both ways.

### `tests/qtest/cxl-type2-transport-test.c`
The test process plays the host itself (a raw socket with hand-written frames). This drives cases
a well-behaved peer never produces:
- A malformed frame causes teardown and reconnect. The test also checks that `peer_memsize` was
  forgotten and that the new connection re-runs the handshake.
- A peer disconnect with a request in flight resolves it with `ERR_CONN`.
- A silent peer resolves the request with `ERR_CONN` via the watchdog (`-m slow` only).
- Tag exhaustion: 255 requests are accepted and the 256th is refused.
- Link status: the register follows the link through up, down and reconnect, the generation
  moves on each change, and the vector goes pending only once the interrupt is enabled.

All 17 tests pass (`QTEST_QEMU_BINARY=./qemu-system-x86_64`, transport suite with `-m slow`).

### Manual test
Run `scripts/start-host.sh` and `scripts/start-device.sh`, then use `cxl_accel_reg_test.c`
in-guest. A two-guest test that writes on one side and reads on the other through the kernel
driver is still TODO.

## Open Issues
1. **Unresolved design questions.**
   - Should `STATUS_ERR_OOB` actually be sent for out-of-range DPAs instead of `ERR_IO`?
   - An access straddling the volatile/persistent boundary is rejected (`dpa_to_as`, :640-653).
     That's fine while only one memdev is used.
   - Missing Type 2 registers/tables have not been audited.
