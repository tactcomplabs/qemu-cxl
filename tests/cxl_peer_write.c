// cxl_traffic_device.c
#include "cxl-common.h"

#define NWORDS 32 /* does NOT cover whole range yet */

/* Expected value of word i in the traffic pattern. */
#define PATTERN(i) (1ULL << ((i) % 64))

/*
 * Check words [0, nwords) against PATTERN(i), printing each mismatch.
 * Returns the number of bad words; a faulting access counts as bad.
 */
static int check_pattern(const volatile void *p, size_t nwords) {
  const volatile uint64_t *a = (const volatile uint64_t *)p;
  int bad = 0;

  for (size_t i = 0; i < nwords; i++) {
    uint64_t v;

    if (cxl_read(&a[i], &v, sizeof(v))) {
      printf("index %zu readback faulted (link down?)\n", i);
      bad++;
    } else if (v != PATTERN(i)) {
      printf("index %zu readback is incorrect: 0x%" PRIx64 "\n", i, v);
      bad++;
    }
  }
  return bad;
}

/* Write PATTERN(i) to words [0, nwords); 0 iff every store succeeded. */
static int write_pattern(volatile void *p, size_t nwords) {
  volatile uint64_t *a = (volatile uint64_t *)p;

  for (size_t i = 0; i < nwords; i++) {
    uint64_t v = PATTERN(i);

    if (cxl_write(&a[i], &v, sizeof(v)))
      return -1;
  }
  return 0;
}

int main(void) {
  // volatile to acknowledge data can change via other sources (the peers)
  volatile void *p;
  int fd, incorrect;

  fd = cxl_open_dev(CXL_CHARDEV_PATH);
  if (fd < 0)
    return 1;

  p = get_region(fd);
  if (p == MAP_FAILED)
    return 1;

  if (write_pattern(p, NWORDS)) {
    printf("Error: write to cxl-accel device memory faulted\n");
    put_region(p);
    close(fd);
    return 1;
  }
  incorrect = check_pattern(p, NWORDS);

  if (incorrect)
    printf("Error: cxl-accel device memory readback incorrect\n");
  else
    printf("cxl-accel device memory readback OK\n");

  put_region(p);
  close(fd);
  return incorrect ? 1 : 0;
}
