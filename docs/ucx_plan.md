# UCX over QEMU CXL Type 2 implementation plan

## Step by Step Busy-poll plan

1. Guest-side access primitive
Get a minimal, predictable way for a userspace process to read/write the CXL aperture: `mmap()` the BAR resource with uncached/device memory attributes, and 
write a tiny wrapper (`cxl_read8/16/32/64`, `cxl_write8/...`) using volatile pointers so accesses 
aren't merged, cached, or reordered by the compiler. 

2. Decide and hardcode the aperture layout
Since there's one fixed window and no dynamic segment creation, pick a static memory map up front, e.g.:
```
[0,            CTRL_SIZE)              -> FIFO control block (head/tail)
[CTRL_SIZE,    CTRL_SIZE+FIFO_BYTES)   -> FIFO ring (AM elements)
[CTRL_SIZE+FIFO_BYTES, window_end)     -> bump-allocated RMA region
```
Both peers must agree on this identical layout since it's static.

3. Scaffold the new UCT component
Create `uct/cxl/{cxl_md.c, cxl_md.h, cxl_iface.c, cxl_iface.h, cxl_ep.c, cxl_ep.h}`, register a component (`uct_component_t`) and a single transport under it,
and wire it into `configure.m4/Makefile.am` so `--with-cxl` builds it. Get it to the point where `ucx_info -d` lists the transport with all ops stubbed to 
`ucs_empty_function_return_unsupported`, before implementing anything real.

4. MD: fixed-window allocator + trivial rkey
Implement `mem_alloc/mem_reg/mem_free` as a bump/free-list allocator over the RMA region from step 2. Implement `mkey_pack` as `{offset, length}` and `rkey_unpack` as 
a no-op (just decode the struct — no attach/mmap needed, the window's already mapped). No `mem_attach`, no per-allocation OS object.

5. Connection setup / addressing
Implement `iface_get_address/ep_get_address/ep_create` to carry whatever identifies "which peer" (if point-to-point for the PoC, this can be nearly empty). Exchange 
this through UCX's normal out-of-band bootstrap (same mechanism any UCT test/perftest uses — not through the CXL device itself). Get a bare `uct_ep_create` and `uct_iface_open` 
round-trip working with every data op still stubbed.

6. RMA: put/get bcopy
Implement `ep_put_bcopy/ep_get_bcopy` as a loop of the volatile accessors from step 1 into `window_base + rkey.offset`. Since each trapped access blocks until acked, these can 
return `UCS_OK` synchronously — no completion bookkeeping needed. Test standalone via `uct_hello_world` or a small handwritten UCT-level test: send a buffer with PUT, read it 
back with GET.

7. AM: FIFO producer/consumer
Port the `mm_iface.c` FIFO algorithm (owner-bit flip per slot, head/tail indices) onto the control block from step 2. `ep_am_short/ep_am_bcopy` write an element and bump head; 
`iface_progress` reads tail's next slot, checks the owner bit, and if set, copies the element out, invokes the registered handler, and advances tail. This is the piece to 
test most carefully in isolation (see gotchas below) before layering UCP on top.

8. Progress / busy-poll wiring
Implement `iface_progress` to just poll the FIFO head as in step 7 — no event `fd`, no `iface_event_fd_get` for now (leave unsupported so UCP workers know to `busy-poll` rather 
than `epoll-block`). Confirm a UCP worker calling `ucp_worker_progress()` in a loop actually drains AM messages.

9. End-to-end smoke test
Bring up two UCP workers (one per VM) over this transport only (force `UCX_TLS=cxl` or equivalent), and run something minimal — `ucp_tag_send/ucp_tag_recv` of a small buffer,
then a buffer large enough to force rendezvous (so PUT/GET, not just AM, gets exercised). This is the point where wireup, AM, and RMA all have to cooperate correctly for the first time.

10. Expand test coverage
Once basic tag send/recv works, run it under `ucx_perftest` (ignoring the numbers, just checking it completes) and, if available, a subset of UCX's gtest suite pointed at 
this transport, to shake out edge cases (zero-length messages, multiple concurrent EPs, teardown/flush ordering).

## Potential bugs, deadlock, or failures

- FIFO ordering assumption may not hold. The producer/consumer algorithm depends on the reader observing the payload write before the owner-flag write, in that order, 
every time. This held on real hardware via cache coherence; here it holds only if the socket relay is a single ordered stream with no concurrent/reordered delivery. 
If the device model ever services multiple in-flight trapped accesses out of order (e.g., multithreaded relay, or separate reads/writes racing), you get silent data 
corruption or a consumer that spins forever waiting for an owner-bit flip that already happened out of order. Test this specifically and in isolation before trusting it under UCP.
- Non-atomic multi-byte control fields. head/tail are 64-bit; if the device can't relay a 64-bit access as one atomic operation (splits it into narrower trapped accesses), 
a concurrent reader can observe a torn value. Confirm the device supports whatever access width you use for the control fields, or use two 32-bit halves you can validate 
independently.
- Compiler/mmap caching eliding "redundant" accesses. If the aperture isn't mapped uncached, or if any access goes through a non-volatile path, the compiler may cache a 
value across two source-level reads instead of re-triggering a trap, giving you self-consistent-looking but stale data. This is the easiest bug to introduce here and one 
of the hardest to root-cause.
- Concurrent bidirectional access causing the QEMU emulation to stall itself. If a guest vCPU blocks synchronously waiting for its trapped access to be relayed and acked, 
and the peer's QEMU process is, at that same moment, waiting on its own vCPU (blocked in a symmetric access to the same window) to make progress before it can service the 
inbound request — you get a real deadlock, not just latency. This depends entirely on whether the device emulation's socket handling is reentrant/concurrent with respect 
to locally-initiated traps. Worth explicitly confirming with whoever owns the QEMU device model.
- Busy-poll progress never yielding. Since iface_progress here does expensive round-trip reads, make sure nothing calls it in a tight loop while holding a lock another 
thread needs, and that ucp_worker_progress() callers aren't starving other work (timers, other transports) by spinning here.
- FIFO full with no real backpressure signal. The ring is bounded; if the AM consumer can't keep up (every consumer poll is itself a round trip), the ring fills. Make 
sure uct_ep_am_* correctly returns UCS_ERR_NO_RESOURCE and that ep_pending_add is wired up — otherwise you'll either silently overwrite unread slots or spin forever 
trying to produce into a full ring.
- Reentrancy through AM handlers. A handler invoked from inside iface_progress that itself calls uct_ep_am_*/uct_ep_put_* can re-enter your FIFO/allocator state. Make 
sure indices and the bump allocator aren't left in an inconsistent state if this happens mid-update.
- Fixed-window exhaustion. No dynamic segment growth means UCP's own bounce buffers/rendezvous allocations can exhaust the RMA region faster than you'd expect. Make mem_alloc 
fail cleanly (UCS_ERR_NO_MEMORY) and check that UCP degrades sanely (falls back or errors) rather than assuming infinite MD capacity.
- Two-peer assumption baked into a flat offset address space. The rkey = offset scheme implicitly assumes exactly one peer per window with a shared flat addressing convention. 
If you ever extend to more than two VMs, this addressing model needs rethinking — worth a comment in the code so it's not forgotten.
- Misreported capability flags causing UCP protocol-selection bugs, not just slowness. If iface_query advertises a capability (e.g., zero-copy, or a rendezvous threshold 
tuned for real hardware) that doesn't actually hold for this transport, UCP may choose a protocol path that's not just slow but actually incorrect for this transport's real 
constraints. Keep the advertised flags conservative and only mark something supported once it's individually tested.
