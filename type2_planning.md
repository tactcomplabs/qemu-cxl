# Planning for CXL Type 2 Device QEMU Implementation

## Current Implementation Status
- `cxl-accel` device implemented by Zhi Wang basically piggybacks off the Type 3 device implementation, while adding necessary capability registers
- Since it basically inherits all of Type 3 behavior, it represents the memory region through a host memory backend call 
  - We need it to represent the region as I/O, then direct accesses across IPC to another QEMU instance (might have to serialize them all?)
  - Need to take care in the IPC interactions to not allow deadlocks
  - Could be facilitated by `IOThread`s and their `AioContext`
- IPC method in the QEMU device implementation could be pipes/sockets/shared memory communication(?)
- Are there any other registers or tables missing for Type 2?

## Expected Structure
- If possible, use full CXL Type 2 driver built into kernel
- Type 2 device implementation handles IPC 
- Spawn two separate QEMU guests, each with a Type 2 device exposing the other's address space
- Start without QEMU cache emulation, which is only provided in a plugin; skip bias implementation 
as long as caches are not being emulated
- Without caches, implementation can be symmetrical

## Background on Pipes/Sockets/IPC in QEMU
- Anonymous pipes require processes to have a common parent, and the two QEMU instances probably won't in this case, so not the best option
- Named pipes (mkfifo) don't require that. QEMU already has a chardev pipe backend (chardev/char-pipe.c:121-154) but these are generally used for connecting a host pipe to an emulated chardev, so probably doesn't fit for our purposes
- Full duplex needs two FIFOs (one per direction) since each is unidirectional, versus one fd for a Unix domain socket. Since we will have a peer-to-peer connection where both QEMU instances need to be able to send requests and service the other's requests, each FIFO must carry both request and response messages in that direction, demuxed by a transaction ID in a fixed-size header (pipes have no message boundaries, this framing requirement is identical for a SOCK_STREAM unix sockets too; unsure about SOCK_SEQPACKET).
- Sockets offer listen()/accept()/connect() semantics and a cleaner peer-crash signal (ECONNRESET vs. a FIFO's EOF/EPIPE). These are implementable by hand for FIFOs but not included

## Background on QEMU (KVM) Threading and IOThreads
- The BQL is `qemu_global_mutex`, wrapped by `qemu_mutex_lock_iothread()`/`qemu_mutex_unlock_iothread()` (`softmmu/cpus.c:68,493-507`, declared `include/qemu/main-loop.h:263,327-344`). The header comment calls it "the coarsest lock in QEMU" and warns that holding it blocks the main loop's timers/BHs/chardev callbacks.
- Each vCPU runs its own thread (softmmu/cpus.c, qemu_kvm_cpu_thread_fn). In kvm_cpu_exec() (accel/kvm/kvm-all.c:2953), BQL is dropped once at kvm-all.c:2965 before entering the KVM_RUN loop (kvm-all.c:2992).
- The key fact for this design: for KVM_EXIT_MMIO/KVM_EXIT_IO (kvm-all.c:3029-3048), the code is explicitly commented "called outside BQL" and dispatches straight to address_space_rw() without reacquiring BQL. This tree has removed the old MemoryRegionOps.global_locking auto-lock behavior — memory_region_dispatch_read/write (softmmu/memory.c:1457,1507) take no BQL themselves. So a KVM vCPU trapping into our cxl-accel MMIO callback normally holds no BQL at all.
- Practically: other vCPU threads that are still inside their own KVM_RUN keep running guest code completely unaffected by what our callback does, since they don't need BQL for that. The main loop only stalls if we explicitly take BQL and hold it a long time.
- Caveat: other entry points into the same callback (HMP x/xp, gdbstub memory reads, migration, ROM load) run on the main thread, which does hold BQL. So the callback can be entered both with and without BQL depending on the caller — it can't assume either. TODO: What would cause other code to read our MMIO CXL region? Anything?
- QEMU still has a canonical pattern for a thread that must block until an IOThread-serviced condition becomes true without deadlocking: IOThread/AioContext (include/sysemu/iothread.h:23-30, iothread.c:39-71,189) run their own aio_poll() loop independent of BQL (used by virtio-blk/scsi dataplane, hw/block/dataplane/virtio-blk.c:125), and AIO_WAIT_WHILE (include/block/aio-wait.h:78-113) is how a caller waits on that AioContext's progress, using aio_context_acquire/release (an AioContext-local lock) rather than the BQL, with qemu_get_current_aio_context() (util/async.c:738-749) transparently treating a BQL-holding vCPU thread as "the main context" so it still works from that path. TODO: still very unsure about AioContext/IOThread and how to use them
- msix_notify/pci_set_irq (hw/pci/msix.c:79, hw/pci/pci.c:1632) have no BQL requirement — the underlying MSI trigger does an RCU-protected address_space_stl_le() DMA write, so raising the interrupt from an IOThread (no BQL) is fine.
- QemuEvent/QemuSemaphore (include/qemu/thread.h:9-10,177-187) are the primitives to hand a "response arrived" signal from an IOThread callback to a blocked vCPU thread.

## Step by Step Plan
1. Topology: two QEMU instances communicating peer-to-peer by way of each of their `cxl-accel` devices. Each cxl-accel device is symmetric: it can send a memory request to the peer (its own guest touched the HDM-decoded region) and must service incoming requests (the peer's guest touched the range that maps to this process's real memory).

2. Transport setup (two named FIFOs; could probably be swapped with sockets): At realize() time (new override needed in cxl_accel_class_init, hw/mem/cxl_type3.c:1530 — currently inherits ct3_realize completely), each instance opens two pre-existing FIFOs, one for outbound, one for inbound — flags `O_RDWR | O_NONBLOCK` would avoid open-ordering deadlock issues (otherwise the reading side has to open first I think). New `cxl-accel` device properties: pipe-path-out=, pipe-path-in= (or a single base path if we keep a .in/.out convention). Is a handshake needed?

3. MemoryRegion: MMIO-forwarding, not host RAM-backed. Replace the HostMemoryBackend-derived region entirely for `cxl-accel`: use memory_region_init_io() with custom MemoryRegionOps whose read/write callbacks serialize {opcode, tag, dpa_offset, size, data} onto the outbound FIFO, block, and wait for the matching tagged response on the inbound FIFO. There is no local backing store at all so every guest load/store is a round-trip to the peer's real memory. This would replace cxl_setup_memory()'s hostvmem/hostpmem path (cxl_type3.c:579-648) for `cxl-accel` specifically, so it would be cleaner to design a new memory setup function for just the type 2 device.

4. Threading model: MemoryRegionOps callbacks normally run on the vCPU thread holding the BQL; blocking that thread on a synchronous pipe round-trip will stall the whole VM and if the main loop that services the inbound FIFO is the same thread that's now blocked, it would cause a deadlock. We need an IOThread to handle both FIFOs' event loop, with the vCPU thread dropping the BQL and waiting on a condvar/semaphore keyed by transaction tag until the IOThread signals arrival of the matching response. The code needs to be re-entrant: while A is blocked waiting on B's response, B may send a request to A's  memory and if A's IOThread only waits to receive the expected response and ignores incoming requests until its own wait completes, there will be a deadlock. The IOThread must service incoming requests concurrently with outstanding outbound waits. TODO: I am still really confused about how IOThreads are intended to be used

5. HDM decoder / address space wiring: memory_region_init_io regions are dispatched by address_space_read/write exactly like RAM regions (cxl_type3_read/write, cxl_type3.c:834-864), so the existing DPA to HPA decoder-commit shouldn't need to change, but the new IO region address space specific to `cxl-accel` should replace wherever hostvmem_as would have been used, and the decoder commit sizing has to line up with the region size (which should be agreed on by the two QEMU peer instances somehow, probably during transport setup).

6. Fidelity/performance caveat to confirm before building. Flagging this explicitly since it's a consequence of the redesign, not an implementation detail: turning the CXL.mem window into a synchronous MMIO trap means every guest load/store now VM-exits and round-trips over a pipe, with no native-speed cacheable access — very different from the earlier shared-mmap design, which gave true zero-copy access at the cost of needing a separate coherency signal. This is likely fine if the "device driver" side only does coarse driver-mediated copies (plausible for a CXL type-2 accelerator using explicit bias-flip/DMA-style semantics), but would be unworkable if you intend arbitrary guest code to transparently load/store through this window at memory speed. Worth confirming which access pattern you actually need before Stage 3 is implemented, since it's the deciding factor between this design and going back to shared-memory-plus-doorbell.

NOTE: Because we opt to use name-pipes (FIFOs) or sockets for communication, don't keep shadow copies of the peer's memory, or emulate cache behavior, I think we can skip implementing a doorbell mechanism since the reads/writes from the peer should take effect immediately and they will be serialized. However, if using QEMU with KVM and host CPU involves the use of the CPU cache, it may become necessary, and could add other complications

7. Life cycle/peer-crash handling: For FIFOs we can detect peer exit via read() returning 0 (writer closed) or write() failing EPIPE (must ignore SIGPIPE). No listen/reconnect semantics exist for FIFOs, so reconnecting after a crash means both sides re-opening the same FIFO paths again. We should probably raise a CXL error/event-log entry (existing machinery in hw/cxl/cxl-events.c) in that case to start. Alternatively, unix sockets might provide more stable behavior and easier reconnection through the server-client structure.

8. Building: No new meson entry needed if kept inline in cxl_type3.c; if split out, add next to it in hw/mem/meson.build:6-7 under CONFIG_CXL_MEM_DEVICE.

9. Testing: For a manual test mkfifo the two paths, launch both `qemu-system-x86_64 -device cxl-accel,pipe-path-out=...,pipe-path-in=...` instances, drive a guest-side write on one side and read on the other, and confirm the round trip. Extend tests/qtest/cxl-test.c with a same-process loopback pair for the framing/tag-matching logic in isolation from real pipe I/O.

### Extra Threading/Deadlock Notes

Since nothing serializes concurrent MMIO dispatch in this version of QEMU, the type 2 device must do its own locking, because multiple vCPUs could now call the forwarding read/write callback truly concurrently from separate threads.

1. Dedicated IOThread (IOThread object) owns both FIFO fds via its own AioContext, registered with aio_set_fd_handler, not the main loop's default context. This thread never touches BQL for anything relating to the pipe.
2. Outbound path (this guest's vCPU accesses remote memory) — the MemoryRegionOps read/write callback:
  - Checks qemu_mutex_iothread_locked(). If true (rare — monitor/gdbstub/migration path), drop it before blocking and reacquire after; if false (the normal KVM-trap case), don't touch BQL at all.
  - Allocates a transaction tag (atomic counter) and registers a QemuEvent for it in an outstanding-request table protected by a private QemuMutex (not BQL, since that would block the main loop).
  - Writes the request frame to the outbound FIFO under a private write-mutex guarding that fd, since two vCPU threads could otherwise interleave partial frames on the same byte stream.
  - Calls qemu_event_wait() on its own event. This blocks only the calling vCPU's thread — other vCPUs keep running inside their own KVM_RUN, and the main loop keeps running since BQL isn't held.
  - On wake, reads the response payload the IOThread stashed, reacquires BQL only if it was dropped, returns.
3. Inbound path (IOThread's fd handler on the peer's FIFO) demuxes each frame by tag/type:
  - Response frame: look up the tag in the outstanding-request table, copy the payload into the waiter's slot, qemu_event_set() to wake it. No blocking here.
  - Request-from-peer frame (peer wants to access this guest's memory): service it immediately inline on the IOThread — memcpy into/out of the local backing buffer under a small private mutex — then write the response frame straight back out under the same write-mutex as (2). This branch never waits on anything, so it can't be the blocked side of a cross-dependency.
4. Why this avoids re-entrancy deadlock problems (A blocked on B while B needs something from A): the peer-request-servicing work always runs on the IOThread, never on a vCPU thread. So if A's vCPU is blocked waiting on B, and B's guest concurrently accesses A's memory, B's IOThread handles that independently of whatever B's vCPU threads are doing so no thread is simultaneously waiting on a response and needs to service an incoming request.
5. Correctness requirement introduced by KVM's BQL-free MMIO dispatch: the outbound-fd write-mutex, the outstanding-request table mutex, and the local-buffer mutex are the only things that serialize concurrent guest accesses across vCPUs. If more than one vCPU can access this region simultaneously (multi-threaded guest software), the transaction/tag design must support concurrent outstanding requests, not just one-at-a-time.
6. Interrupt-based notification (if we use one for a peer-disconnect event, for example) can call msix_notify directly from the IOThread with no BQL usage.
