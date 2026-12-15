# UCX CXL Transport: Parallel Implementation Plan

This plan splits the remaining CXL UCT transport work (connection setup and
addressing, RMA put/get bcopy, AM short/bcopy over a FIFO, and busy-poll
progress) into two tracks that can proceed simultaneously, after a short
shared "contract" commit. 
Scope assumptions: proof of concept, performance is not a concern, exactly two
QEMU guests. Testing targets both x86 and RISC-V. The tracks below were written
for one UCX process per guest; §2.1 describes how the transport later grew to
several processes per guest, and supersedes the single-FIFO layout in §4.2,
§4.4 and §5.

Paths are relative to the `qemu-cxl` repository root.

## 1. Ground Facts and Consequences

| Fact | Source | Consequence |
|---|---|---|
| Every load or store through `aperture_base` waits for the peer's completion before it returns | `qemu/hw/mem/cxl_type2.c` (`cxl_accel_mmio_access`) | `put_bcopy`/`get_bcopy` complete when they return. `ep_flush`/`fence` can stay as the base no-ops. |
| Aperture accesses must be 1–8 bytes | `qemu/hw/cxl/cxl-host.c` (`cfmws_ops`) | No `memcpy`, vector or `pack_cb` access to the aperture. Use helpers that make individual accesses of at most 8 bytes. |
| Before the device handshake, `peer_memsize = 0`, so every aperture access fails silently (reads return garbage) | `qemu/hw/mem/cxl_type2.c` (`cxl_accel_mmio_access`) | Start UCX only after both guests report link up. |
| The local store is PCI BAR 5, a RAM alias of the host memory backend | `qemu/hw/mem/cxl_type2.c` (`cxl-accel-local-bar`) | Local guest accesses never reach the device. Peer accesses become a `memmove` into the same RAM on the QEMU I/O thread (`cxl_accel_read_mem`/`cxl_accel_write_mem`). |
| The guest driver maps both devices with `pgprot_noncached` | `kernel/drivers/cxl/accel/native.c` | Fine for the aperture. A problem for the local store on RISC-V (§3.2). |
| UCP registers its sync AM handlers only if the iface sets `UCT_IFACE_FLAG_CB_SYNC` | `ucx/src/ucp/core/ucp_worker.c` | `CB_SYNC` is required. |
| UCP rejects AM lanes with `cap.am.max_bcopy < UCP_MIN_BCOPY` (64) | `ucx/src/ucp/wireup/select.c` | Current 60-byte payload is too small. |
| `rkey_unpack` receives no MD | `ucx/src/uct/api/v2/uct_v2.h` (`uct_rkey_unpack_params_t`) | An rkey can't contain the local `aperture_base`, so `uct_sm_rkey_ptr` would return a wrong pointer. |

## 2. Design rules (both tracks)

1. **Write to the peer through `aperture_base`, read only your own
   `local_base`.** Each guest's receive FIFO and its ack words live in its own
   memdev. Polling never crosses the link.
2. **Every cross-guest control word has exactly one writer during operation.**
   The owner writes its own memdev only during iface init. It never clears
   slots or resets fields while running.
3. **Every cross-guest control check is an equality test.** The peer's write
   lands as a `memmove` that may not be a single store. Equality checks can't
   be fooled by a half-written value; `>=`/`<` checks against counters can.
4. **The 8-byte access helpers are mandatory for the aperture.** For the local
   store they're only needed if it stays mapped uncached on RISC-V (§3.2).
5. **Use a full I/O-plus-memory fence at every hand-off point.** Performance
   doesn't matter, so don't try to use the weakest fence that works.
6. **One iface per MD, one MD (slot) per process, one UCP worker per process.**
   Up to `UCX_CXL_SLOTS` processes per guest (§2.1). If any process of a job
   exits, restart the whole job; a slot's new owner doesn't resynchronise
   with peers that still hold stream state for the old one.

### 2.1 Memdev slots (several processes per guest)

Each memdev is split into `UCX_CXL_SLOTS` equal slots (default 4, at most
`UCT_CXL_MAX_SLOTS` = 16; both guests must agree). A process's MD owns one slot:

```
slot k: [k * slot_size, (k + 1) * slot_size),  slot_size = align_down(aperture / nslots, 64)
  CTRL   magic, iface_id, nslots, slot_size, ack[MAX_SLOTS][FIFO_DEPTH]
  rings  MAX_SLOTS x FIFO_DEPTH x 256 B; ring r is written only by peer slot r
  RMA    the rest of the slot; mem_alloc's free list covers only this range
```

- **Aperture size.** `UCX_CXL_APERTURE_SIZE` defaults to `auto`: the smaller of
  the sizes the driver reports for the two chardevs
  (`/sys/class/misc/cxl_accel0/size` and `cxl_accel_local0/size`), so it tracks
  `--cxl-mem-size`. The local one can be smaller, since QEMU clips BAR 5. A
  driver without the attribute means 256 MiB, and a regular file counts as its
  own size. More memory gives each slot a bigger RMA region; the number of
  slots stays explicit, as it trades against that.
- **Layout changes.** The control block and rings are sized by
  `UCT_CXL_MAX_SLOTS` (264 KiB per slot), whatever `nslots` is. Change
  `UCT_CXL_MAGIC` with it, or guests with different builds would misread each
  other's rings while `nslots` and `slot_size` still match.
- **Single writer per word still holds.** Peer slot `r` is the only writer of
  ring `r` in our slot. We are the only writer of `ack[our slot][*]` in the
  peer slot `r`'s control block. Each process polls only rings in its own
  slot, in local memory.
- **Slot ownership.** `fcntl(F_OFD_SETLK)` on byte `k` of the local device:
  the first free slot, or the one `UCX_CXL_SLOT` names. The lock dies with the
  process. OFD locks also conflict between two opens in one process, which the
  gtests rely on.
- **Addressing.** The iface address is `{iface_id, slot}`. The device address
  is a node id: `UCX_CXL_NODE_ID`, which defaults to the machine GUID.
  `is_reachable` rejects peers on the same node, so UCP connects those over
  `sm`. Otherwise it reads the peer slot's control block over the link and
  checks `magic`, `iface_id`, `nslots` and `slot_size`.
- **Per-destination TX state.** Head and pending queue live in the iface,
  indexed by the remote slot, not in the EP. UCP may open several EPs to one
  peer iface (one per lane), and they must share one ring.
- **RMA bounds.** Rkeys stay absolute memdev offsets. Put/get check that the
  range lies within the RMA region of a single slot.
- **Flush and pending sends.** UCP doesn't count a request waiting in a UCT
  pending queue as in flight, and completes a worker flush as soon as every
  iface flush returns `UCS_OK`. So `iface_flush` returns `UCS_INPROGRESS`
  while any destination slot has queued sends, and `ep_flush` returns
  `UCS_ERR_NO_RESOURCE` while its slot can't send (the caller queues the flush
  behind those sends). Before this, an emulated `shmem_get_nbi` + `shmem_quiet`
  could return with no data when a 64-element ring was full.

## 3. Memory ordering and memory types (x86 vs RISC-V)

### 3.1 Ordering

**Who observes whose writes:**

- A peer's FIFO write becomes a sequence of `memmove`s on the local QEMU I/O
  thread. The local guest's vCPU observes them by polling RAM.
- A local guest's store to an RMA buffer is observed later by the peer's
  `get`, which is a read on the local I/O thread.

**x86:** TSO plus synchronous traps already give the needed order. The fences
below cost little and keep the code portable.

**RISC-V (RVWMO), guest side:**

- Loads may be reordered with other loads, and with later stores to different
  addresses.
- `fence rw,rw` doesn't order I/O accesses. On the RISC-V side, aperture
  accesses are I/O; local-store accesses are normal memory, or I/O if the
  noncached mapping is kept with Svpbmt.
- UCX's `ucs_memory_cpu_*_fence()` covers memory only, and
  `ucs_memory_bus_*_fence()` covers I/O only
  (`ucx/src/ucs/arch/rv64/cpu.h`).
- Add to `cxl_io.h`:

  ```c
  #if defined(__riscv)
  #  define uct_cxl_fence() asm volatile("fence iorw, iorw" ::: "memory")
  #elif defined(__x86_64__)
  #  define uct_cxl_fence() asm volatile("mfence" ::: "memory")
  #else
  #  define uct_cxl_fence() __atomic_thread_fence(__ATOMIC_SEQ_CST) /* revisit */
  #endif
  ```

**RISC-V host (KVM) side:**

- The I/O thread applies the payload frame and then the `seq` frame as two
  separate `memmove`s, with no barrier between them. On a weakly ordered host,
  a vCPU on another hart may see the new `seq` before the payload.
- Fix in QEMU: `smp_wmb()` after the write in `cxl_accel_write_mem`
  (`qemu/hw/mem/cxl_type2.c`), before the completion is queued. It's harmless
  on x86.

**Testing gap:** a RISC-V guest under TCG on an x86 host inherits the host's
strong ordering. Missing fences won't show up there. Only RISC-V KVM on real
hardware (or another weakly ordered host) tests them. Until then, the fence
points listed in Track B (§6) are the only protection, so review them
deliberately.

### 3.2 Memory types

The local store is RAM on the host and is accessed by the host I/O thread with
normal cached attributes. The guest maps it uncached.

- **x86 KVM:** On Intel EPT, the host normally ignores the guest's memory type
  for RAM, so the guest's accesses are effectively write-back. On AMD NPT, the
  guest's uncached type can take effect. Uncached accesses on x86 still stay
  coherent with host caches, so x86 has no correctness issue, only slowness.
- **RISC-V KVM:** With Svpbmt, `pgprot_noncached` gives PBMT=IO. The guest's
  uncached I/O view then differs from the host's cached view of the same RAM.
  The Svpbmt spec doesn't guarantee coherence or ordering for mismatched
  attributes without cache maintenance. **A guest can read stale data or lose
  writes.** Without Svpbmt, the attribute is ignored. The behavior therefore
  depends on the platform.
- **RISC-V with PBMT=IO also has I/O access restrictions.** Misaligned accesses
  fault, and `memcpy` or vector code on application buffers handed out by
  `mem_alloc` can raise SIGBUS. This applies to ordinary application code, not
  just the transport.
- **TCG:** memory types aren't modeled, so this bug can't appear under TCG
  either.

**Decision (pre-split):** change `cxl_accel_native_local_mmap` to a normal
cached mapping. It's RAM on both sides, so cached is the correct type. The
aperture keeps `pgprot_noncached`, which is required because it's MMIO.

If that can't be done in time, route all local-store accesses on RISC-V
through the access helpers as well. This also applies to application buffers,
which can't realistically be routed through helpers. So the driver change is
the real fix.

### 3.3 Aperture accesses on RISC-V

- KVM's RISC-V MMIO emulation decodes only scalar loads and stores (including
  compressed ones). Vector or misaligned accesses to the aperture fail.
- The helpers must therefore make naturally aligned 8-byte accesses through
  `volatile` pointers (which also prevents auto-vectorization), with
  single-byte accesses for unaligned ends.
- An aligned `ld`/`sd` on RV64 completes as a single access.

### 3.4 Mixed-architecture peers

Both architectures are little-endian, and all shared structures use
fixed-width fields. The layout uses `UCS_SYS_CACHE_LINE_SIZE`, which is a
per-architecture macro. Replace it with a literal `64` in `cxl_md.h` so an x86
guest and a RISC-V guest compute the same offsets. Whether mixed pairs are
supported is still undecided; this change keeps the option open at no cost.

## 4. Pre-split contract commit

After this lands, each track only fills in function bodies it owns.

### 4.1 Platform prerequisites (outside UCX; can proceed in parallel)

- **Kernel:** cached mapping for `cxl_accel_local*` (§3.2). Suggested owner: A.
- **QEMU:** `smp_wmb()` in `cxl_accel_write_mem` (§3.1). Suggested owner: B,
  since FIFO correctness depends on it.

### 4.2 Aperture layout (`cxl_md.h`)

```c
#define UCT_CXL_ALIGN          64    /* literal, arch-independent */
#define UCT_CXL_FIFO_ELEM_SIZE 256   /* am.max_bcopy 240, am.max_short 232 */
#define UCT_CXL_FIFO_DEPTH     64
#define UCT_CXL_MAGIC          /* fixed constant */

typedef struct uct_cxl_ctrl {
    uint64_t magic;                    /* owner, at init                    [A] */
    uint64_t iface_id;                 /* owner, at init; peer reads in
                                          is_reachable                      [A] */
    uint64_t ack[UCT_CXL_FIFO_DEPTH];  /* PEER writes ack[i] = seq it consumed
                                          from slot i of OWNER's tx stream  [B] */
} uct_cxl_ctrl_t;

typedef struct uct_cxl_fifo_elem {
    uint64_t seq;        /* written last; valid iff == consumer index + 1 */
    uint32_t length;
    uint8_t  am_id;
    uint8_t  reserved[3];
    uint8_t  payload[UCT_CXL_FIFO_ELEM_SIZE - 16];
} UCS_S_PACKED uct_cxl_fifo_elem_t;
```

- Add static asserts on sizes and 8-byte alignment.
- `UCT_CXL_CTRL_SIZE = ucs_align_up(sizeof(uct_cxl_ctrl_t), UCT_CXL_ALIGN)`.
- The FIFO and RMA offsets follow from it, as they do currently.
- A zeroed FIFO and ack array mean "empty, all slots free".
- Freezing sizes now matters because `UCT_CXL_RMA_OFFSET` depends on them, and
  any change means rebuilding both guests.

### 4.3 Access helpers and fence (new `cxl_io.h`)

```c
void     uct_cxl_io_write(void *mmio_dst, const void *src, size_t len);
void     uct_cxl_io_read(void *dst, const void *mmio_src, size_t len);
uint64_t uct_cxl_io_read64(const void *mmio);          /* aligned */
void     uct_cxl_io_write64(void *mmio, uint64_t val);  /* aligned */
#define  uct_cxl_fence() ...                            /* §3.1 */
```

- Copy with aligned 8-byte `volatile` accesses in the middle and single bytes
  at unaligned ends.
- Unit-test on `malloc`'d memory.
- `pack_cb`/`unpack_cb` never touch the aperture; they work on host bounce
  buffers.
- Each track owns its own bounce buffer: A's per-iface buffer for RMA, B's on
  the stack for 256 bytes or less. That way an AM handler that issues a `put`
  from inside progress can't overwrite a buffer in use.

### 4.4 Iface struct, init and cleanup (`cxl_iface.h` / `cxl_iface.c`)

```c
typedef struct uct_cxl_iface {
    uct_base_iface_t super;
    uint64_t         id;           /* [A] ucs_generate_uuid() */
    uct_cxl_ctrl_t  *local_ctrl;   /* local_base    + CTRL_OFFSET */
    uct_cxl_ctrl_t  *remote_ctrl;  /* aperture_base + CTRL_OFFSET */
    struct {                       /* [B] */
        uct_cxl_fifo_elem_t *fifo; /* aperture_base + FIFO_OFFSET: peer's RX */
        uint64_t             head;
        ucs_queue_head_t     pending;
    } tx;
    struct {                       /* [B] */
        uct_cxl_fifo_elem_t *fifo; /* local_base + FIFO_OFFSET: own RX */
        uint64_t             tail;
    } rx;
} uct_cxl_iface_t;
```

Init does these steps, in order:

1. Fail with `UCS_ERR_BUSY` if the new MD field `md->iface_in_use` is set, then
   set it.
2. Zero your own control block and FIFO through `local_base`.
3. `uct_cxl_fence()`.
4. Write `iface_id` and `magic`.

Cleanup clears `iface_in_use`.

**Startup rule:** zeroing is race-free because the peer can only send after it
has our iface address, which only exists after init. Restarting only one side
isn't supported.

### 4.5 EP, device and query: written once with final values

- **EP:** no per-EP state. AM transmit state is per-iface, and RMA needs only
  the iface.
- **Device:** `query_tl_devices` returns one device, `cxl0`, of type
  `UCT_DEVICE_TYPE_SHM`.
- **Query flags:** `PUT_BCOPY | GET_BCOPY | AM_SHORT | AM_BCOPY | PENDING |
  CB_SYNC | CONNECT_TO_IFACE`.
- **Addresses:** `iface_addr_len = 8`, `device_addr_len = ep_addr_len = 0`.
- **AM caps:** `cap.am.*` computed from the element macros.
- **RMA caps:** `cap.put/get.max_bcopy = UCT_CXL_RMA_MAX_BCOPY` (A owns the
  value, for example 8192).
- **Perf numbers:** `latency`, `bandwidth` and `overhead` must be nonzero
  placeholders, or UCP's lane selection misbehaves.

**Done when:** `ucx_info -d` lists `cxl/cxl0` and both guests can open the
iface.

## 5. Track A: Addressing and RMA

1. **Addressing.**
   - `get_address` writes `iface->id`.
   - `is_reachable_v2` returns false if the remote id equals your own; this
     blocks loopback through the peer.
   - Otherwise it reads `remote_ctrl->magic` and `iface_id` with
     `uct_cxl_io_read64` and checks they match. That proves the address belongs
     to the guest on the other end of the link and fails cleanly if the link is
     down.
2. **MD attributes.**
   - Set flags to `UCT_MD_FLAG_ALLOC | UCT_MD_FLAG_NEED_RKEY`, with `max_alloc`
     equal to the RMA size and `rkey_packed_size`.
   - `mem_reg`/`mem_dereg` return unsupported. Otherwise UCP registers heap
     buffers and packs rkeys pointing outside the memdev.
   - Remove `.rkey_ptr` and `UCT_COMPONENT_FLAG_RKEY_PTR`.
3. **Rkeys.**
   - Packed rkey: `{seg_offset, seg_address, length}`. `seg_address` is the
     owner's virtual address, which is the space UCP's `remote_addr` uses. It's
     only ever used in arithmetic, never dereferenced.
   - `mkey_pack` asserts the memh is a CXL segment.
   - `rkey_unpack` decodes into a small allocated struct (released by
     `rkey_release`), or a packed integer if one fits.
4. **Put/get.**
   - Compute `off = seg_offset + (remote_addr - seg_address)` and check that
     `[off, off+len)` lies within the segment and within
     `[RMA_OFFSET, aperture_size)`.
   - `put_bcopy`: `pack_cb` into the bounce buffer, then
     `uct_cxl_io_write(aperture_base + off, ...)`, return the length.
   - `get_bcopy`: `uct_cxl_io_read` into the bounce buffer, `unpack_cb`,
     return `UCS_OK` with no completion callback.
5. **Tests.** A UCT-level two-guest test, or `ucx_perftest` put/get bcopy. Then
   UCP with `ucp_mem_map(ALLOCATE)` plus `ucp_put_nbx`/`ucp_get_nbx`.
   - Tag rendezvous will **not** exercise RMA, because there's no registration
     and it falls back to AM. [`ucx_plan.md`](ucx_plan.md) step 9 needs
     adjusting.

## 6. Track B: AM over the FIFO, plus progress

### Send (`am_short`/`am_bcopy`), slot `i = head % DEPTH`

1. If `head >= DEPTH` and `local_ctrl->ack[i] != head + 1 - DEPTH`, return
   `UCS_ERR_NO_RESOURCE`. This is a local `volatile` 8-byte load.
2. **Fence F1:** `uct_cxl_fence()`. It orders the ack read before reusing the
   slot. It also publishes the application's earlier local-store writes (for
   example, an RMA buffer the peer will `get`) before the message announcing
   them.
3. Build the element in a stack buffer: header word plus payload for short,
   `pack_cb` for bcopy.
4. `uct_cxl_io_write` the length, `am_id` and payload into `tx.fifo[i]`.
5. **Fence F2:** `uct_cxl_fence()`.
6. `uct_cxl_io_write64(&tx.fifo[i].seq, head + 1)`, then `head++`.

### Progress, slot `i = tail % DEPTH`

1. Read `s = rx.fifo[i].seq` locally with a `volatile` 8-byte load. If
   `s != tail + 1`, there's nothing to do.
2. **Fence F3:** `uct_cxl_fence()`, so `seq` is read before the payload.
3. Copy the length, `am_id` and payload to a stack buffer. Check `length`
   against the maximum and `am_id < UCT_AM_ID_MAX`; a buggy peer can write
   anything here.
4. **Fence F4:** `uct_cxl_fence()`. The payload reads must finish before the
   slot is released, because on RISC-V a later I/O store can otherwise overtake
   them.
5. `uct_cxl_io_write64(&remote_ctrl->ack[i], tail + 1)`, then `tail++`.
6. Call `uct_iface_invoke_am` on the stack copy. State is already consistent if
   the handler re-enters a send.
7. Dispatch the pending queue.

### Pending

- `ep_pending_add` queues the request and returns `UCS_OK` when the next slot
  isn't free, or returns `UCS_ERR_BUSY` when it is. Use the queue helpers in
  `ucx/src/uct/base/uct_iface.h` (`uct_pending_req_queue_push`,
  `uct_pending_queue_dispatch`, `uct_pending_queue_purge`).
- `ep_pending_purge` filters by EP.
- This is required for correctness, not performance. With an always-BUSY
  `pending_add`, two guests with full FIFOs both spin inside
  `ucp_request_send` and neither drains: a deadlock.

### Tests before UCP

- Single-process unit tests of send and progress on `malloc`'d memory: point
  the transmit FIFO and the receive FIFO at the same buffer, and the remote and
  local control blocks at the same block.
- Wraparound past 64 elements.
- Full FIFO returns `NO_RESOURCE`, and the queued request runs once acks
  arrive.
- A deliberately half-written `seq` or ack is rejected.
- Then `ucx_perftest` AM short/bcopy across both guests.

## 7. Order, integration and test matrix

```
contract commit (together) ─┬─ A1 addressing ──── A2–A5 RMA
                            └─ B unit-tested FIFO ── B two-guest (needs A1)
kernel cached local mmap (A) ┐
QEMU smp_wmb (B)             ┴── needed before any RISC-V KVM run
                                     └── both: UCX_TLS=cxl UCP tag send/recv
```

- A1 is small and is the only thing blocking B's two-guest testing, so A should
  land it first.
- The first UCP end-to-end test (wireup only works over AM) needs A1 and B. RMA
  is only exercised by the explicit put/get test.
- After the contract commit, the only shared file is `cxl_iface.c`, edited only
  inside functions each track owns.

| Configuration | What it catches |
|---|---|
| x86 guests, KVM | Functional bugs, normal development loop |
| RISC-V guests, TCG on an x86 host | Problems specific to the RISC-V build and ISA (aperture access widths, compressed instructions). **Can't catch** missing fences or memory-type mismatches. |
| RISC-V guests, KVM on RISC-V hardware | The only configuration that tests §3.1 and §3.2. Plan for it before calling the PoC portable. |
