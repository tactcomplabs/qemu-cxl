/*
 * OpenSHMEM test of the UCX cxl transport, for 2 or more PEs (e.g. 2 per
 * guest). Every PE talks to every other PE, so the PE pairs that span the two
 * guests go over cxl, and pairs within a guest go over shared memory.
 *
 * What reaches which cxl operation (run with UCX_PROTO_INFO=y to confirm):
 *   - heap (shmem_malloc) put/get: cxl RMA (put short, bcopy, zcopy; get
 *     bcopy, zcopy), provided UCX_ALLOC_PRIO=md:cxl places the heap in
 *     the memdev
 *   - static put/get and all atomics: UCP's emulation over cxl active
 *     messages, which needs SHMEM_PROGRESS_THREADS on every PE
 *
 * Build: oshcc -O2 -g -fno-pie -no-pie -o shmem_cxl_rma shmem_cxl_rma.c
 * (non-PIE, so static data is at the same address on every PE). Run with
 * scripts/guest/run-shmem.sh. Exits nonzero if any check fails.
 */

#include <shmem.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAX_PES     16
#define HEAP_MAX    (4 * 1024 * 1024) /* largest heap transfer */
#define STATIC_MAX  (64 * 1024)       /* largest static transfer */
#define NBI_CHUNKS  8
#define ATOMIC_ITER 50

/* Heap transfer sizes straddle the transport's put short (256 B) and
 * bcopy (8 KiB) limits */
static const size_t heap_sizes[]   = {8, 255, 256, 257, 8191, 8192, 8193,
                                      65536, HEAP_MAX};
static const size_t static_sizes[] = {8, 257, 8193, STATIC_MAX};

/* Symmetric static data: one receive area per source PE */
static uint8_t static_buf[MAX_PES][STATIC_MAX];
static long static_counter;
static long static_cas_counter;

static long psync[SHMEM_REDUCE_SYNC_SIZE];
static long pwrk[SHMEM_REDUCE_MIN_WRKDATA_SIZE];
static long errors_local, errors_total;

static int me, npes;

static uint8_t pattern(int owner, int src, size_t size, size_t i)
{
    return (uint8_t)(owner * 37 + src * 11 + i * 7 + size);
}

static void fill(uint8_t *buf, int owner, int src, size_t size)
{
    size_t i;

    for (i = 0; i < size; ++i) {
        buf[i] = pattern(owner, src, size, i);
    }
}

static void check(const char *what, const uint8_t *buf, int owner, int src,
                  size_t size)
{
    size_t i;

    for (i = 0; i < size; ++i) {
        if (buf[i] != pattern(owner, src, size, i)) {
            fprintf(stderr,
                    "PE %d: %s from PE %d, size %zu: byte %zu is 0x%02x, "
                    "expected 0x%02x\n",
                    me, what, src, size, i, buf[i],
                    pattern(owner, src, size, i));
            ++errors_local;
            return;
        }
    }
}

/* Sum errors_local over all PEs, print the verdict on PE 0, and reset */
static int report(const char *name)
{
    int i;

    for (i = 0; i < SHMEM_REDUCE_SYNC_SIZE; ++i) {
        psync[i] = SHMEM_SYNC_VALUE;
    }
    shmem_barrier_all();
    shmem_long_sum_to_all(&errors_total, &errors_local, 1, 0, 0, npes, pwrk,
                          psync);
    if (me == 0) {
        printf("%-28s %s\n", name, errors_total ? "FAIL" : "PASS");
        fflush(stdout);
    }
    errors_local = 0;
    shmem_barrier_all();
    return errors_total != 0;
}

/* Each PE puts a distinct pattern into every other PE's area for it */
static void test_put(const char *what, uint8_t *area, size_t stride,
                     const size_t *sizes, size_t nsizes, int nbi)
{
    uint8_t *src = malloc(stride);
    size_t s, chunk, off;
    int peer, k;

    for (s = 0; s < nsizes; ++s) {
        for (k = 1; k < npes; ++k) {
            peer = (me + k) % npes;
            fill(src, peer, me, sizes[s]);
            if (!nbi) {
                shmem_putmem(area + me * stride, src, sizes[s], peer);
                continue;
            }

            /* Several outstanding puts, completed by quiet */
            chunk = (sizes[s] + NBI_CHUNKS - 1) / NBI_CHUNKS;
            for (off = 0; off < sizes[s]; off += chunk) {
                shmem_putmem_nbi(area + me * stride + off, src + off,
                                 (off + chunk > sizes[s]) ? sizes[s] - off :
                                                            chunk,
                                 peer);
            }
            shmem_quiet();
        }

        shmem_barrier_all();
        for (k = 1; k < npes; ++k) {
            peer = (me + npes - k) % npes;
            check(what, area + peer * stride, me, peer, sizes[s]);
        }
        shmem_barrier_all();
    }

    free(src);
}

/* Each PE fills its own area for every source, then every PE gets its
 * pattern from every other PE */
static void test_get(const char *what, uint8_t *area, size_t stride,
                     const size_t *sizes, size_t nsizes, int nbi)
{
    uint8_t *dst = malloc(stride);
    size_t s;
    int peer, k;

    for (s = 0; s < nsizes; ++s) {
        for (k = 0; k < npes; ++k) {
            fill(area + k * stride, me, k, sizes[s]);
        }
        shmem_barrier_all();

        for (k = 1; k < npes; ++k) {
            peer = (me + k) % npes;
            memset(dst, 0, sizes[s]);
            if (nbi) {
                shmem_getmem_nbi(dst, area + me * stride, sizes[s], peer);
                shmem_quiet();
            } else {
                shmem_getmem(dst, area + me * stride, sizes[s], peer);
            }
            check(what, dst, peer, me, sizes[s]);
        }
        shmem_barrier_all();
    }

    free(dst);
}

/*
 * Message passing with fence: put the payload, fence, then set a flag. The
 * receiver waits for the flag, which must imply the payload has landed.
 */
static void test_fence(uint8_t *heap, long *flags)
{
    const size_t size = 8193;
    uint8_t *src      = malloc(size);
    int peer, k;

    memset(flags, 0, npes * sizeof(*flags));
    shmem_barrier_all();

    for (k = 1; k < npes; ++k) {
        peer = (me + k) % npes;
        fill(src, peer, me, size);
        shmem_putmem(heap + me * HEAP_MAX, src, size, peer);
        shmem_fence();
        shmem_long_p(&flags[me], 1, peer);
    }

    for (k = 1; k < npes; ++k) {
        peer = (me + npes - k) % npes;
        shmem_long_wait_until(&flags[peer], SHMEM_CMP_EQ, 1);
        check("fence", heap + peer * HEAP_MAX, me, peer, size);
    }

    shmem_barrier_all();
    free(src);
}

/* Every PE adds to every PE's counter, including its own */
static void test_fetch_add(const char *what, long *counter)
{
    long expected = (long)npes * ATOMIC_ITER;
    long prev_sum = 0; /* also exercises the fetched values */
    long nfetch   = 0;
    int i, peer;

    *counter = 0;
    shmem_barrier_all();
    for (i = 0; i < ATOMIC_ITER; ++i) {
        for (peer = 0; peer < npes; ++peer) {
            if (i % 2) {
                shmem_long_atomic_inc(counter, peer);
            } else {
                prev_sum += shmem_long_atomic_fetch_add(counter, 1, peer);
                ++nfetch;
            }
        }
    }
    shmem_barrier_all();

    if (*counter != expected) {
        fprintf(stderr, "PE %d: %s counter is %ld, expected %ld\n", me, what,
                *counter, expected);
        ++errors_local;
    }
    /* Every fetched value is a count reached before the final one */
    if ((prev_sum < 0) || (prev_sum > nfetch * (expected - 1))) {
        fprintf(stderr, "PE %d: %s fetched values sum to %ld\n", me, what,
                prev_sum);
        ++errors_local;
    }
}

/* All PEs increment PE 0's counter with a compare-and-swap loop */
static void test_cswap(const char *what, long *counter)
{
    long expected = (long)npes * ATOMIC_ITER;
    long old, seen;
    int i;

    *counter = 0;
    shmem_barrier_all();
    for (i = 0; i < ATOMIC_ITER; ++i) {
        old = shmem_long_atomic_fetch(counter, 0);
        while ((seen = shmem_long_atomic_compare_swap(counter, old, old + 1,
                                                      0)) != old) {
            old = seen;
        }
    }
    shmem_barrier_all();

    if ((me == 0) && (*counter != expected)) {
        fprintf(stderr, "PE %d: %s counter is %ld, expected %ld\n", me, what,
                *counter, expected);
        ++errors_local;
    }
}

static void test_collectives(void)
{
    static long bcast_psync[SHMEM_BCAST_SYNC_SIZE];
    static long bcast_src[64], bcast_dst[64];
    static long sum_src[16], sum_dst[16];
    int i;

    for (i = 0; i < SHMEM_BCAST_SYNC_SIZE; ++i) {
        bcast_psync[i] = SHMEM_SYNC_VALUE;
    }
    for (i = 0; i < 64; ++i) {
        bcast_src[i] = (me == 0) ? 1000 + i : -1;
        bcast_dst[i] = -1;
    }
    for (i = 0; i < 16; ++i) {
        sum_src[i] = me + i;
    }
    shmem_barrier_all();

    shmem_broadcast64(bcast_dst, bcast_src, 64, 0, 0, 0, npes, bcast_psync);
    for (i = 0; (me != 0) && (i < 64); ++i) {
        if (bcast_dst[i] != 1000 + i) {
            fprintf(stderr, "PE %d: broadcast element %d is %ld\n", me, i,
                    bcast_dst[i]);
            ++errors_local;
            break;
        }
    }

    for (i = 0; i < SHMEM_REDUCE_SYNC_SIZE; ++i) {
        psync[i] = SHMEM_SYNC_VALUE;
    }
    shmem_barrier_all();
    shmem_long_sum_to_all(sum_dst, sum_src, 16, 0, 0, npes, pwrk, psync);
    for (i = 0; i < 16; ++i) {
        long expected = (long)npes * (npes - 1) / 2 + (long)npes * i;

        if (sum_dst[i] != expected) {
            fprintf(stderr, "PE %d: sum element %d is %ld, expected %ld\n", me,
                    i, sum_dst[i], expected);
            ++errors_local;
            break;
        }
    }

    for (i = 0; i < 100; ++i) {
        shmem_barrier_all();
    }
}

int main(void)
{
    uint8_t *heap;
    long *heap_counter, *flags;
    int failed = 0;

    shmem_init();
    me   = shmem_my_pe();
    npes = shmem_n_pes();

    if ((npes < 2) || (npes > MAX_PES)) {
        if (me == 0) {
            fprintf(stderr, "needs 2 to %d PEs, got %d\n", MAX_PES, npes);
        }
        shmem_finalize();
        return 2;
    }

    heap         = shmem_malloc((size_t)npes * HEAP_MAX);
    heap_counter = shmem_malloc(sizeof(*heap_counter));
    flags        = shmem_malloc(npes * sizeof(*flags));
    if ((heap == NULL) || (heap_counter == NULL) || (flags == NULL)) {
        fprintf(stderr, "PE %d: shmem_malloc failed; raise "
                        "SHMEM_SYMMETRIC_SIZE\n", me);
        shmem_global_exit(2);
    }

    if (me == 0) {
        printf("shmem_cxl_rma: %d PEs\n", npes);
    }

#define NSIZES(_a) (sizeof(_a) / sizeof((_a)[0]))
    test_put("heap put", heap, HEAP_MAX, heap_sizes, NSIZES(heap_sizes), 0);
    failed |= report("heap put");
    test_put("heap put_nbi", heap, HEAP_MAX, heap_sizes, NSIZES(heap_sizes), 1);
    failed |= report("heap put_nbi + quiet");
    test_get("heap get", heap, HEAP_MAX, heap_sizes, NSIZES(heap_sizes), 0);
    failed |= report("heap get");
    test_get("heap get_nbi", heap, HEAP_MAX, heap_sizes, NSIZES(heap_sizes), 1);
    failed |= report("heap get_nbi + quiet");
    test_fence(heap, flags);
    failed |= report("heap put + fence + flag");

    test_put("static put", &static_buf[0][0], STATIC_MAX, static_sizes,
             NSIZES(static_sizes), 0);
    failed |= report("static put");
    test_get("static get", &static_buf[0][0], STATIC_MAX, static_sizes,
             NSIZES(static_sizes), 0);
    failed |= report("static get");

    test_fetch_add("heap fetch_add/inc", heap_counter);
    failed |= report("heap fetch_add/inc");
    test_fetch_add("static fetch_add/inc", &static_counter);
    failed |= report("static fetch_add/inc");
    test_cswap("heap compare_swap", heap_counter);
    failed |= report("heap compare_swap");
    test_cswap("static compare_swap", &static_cas_counter);
    failed |= report("static compare_swap");

    test_collectives();
    failed |= report("broadcast/sum/barrier");

    shmem_free(flags);
    shmem_free(heap_counter);
    shmem_free(heap);
    shmem_finalize();
    return failed;
}
