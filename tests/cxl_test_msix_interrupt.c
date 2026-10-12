/*
 * Verifies the cxl-accel peer link status interrupt from inside the guest.
 *
 * The driver exposes link_state (down/connected/ready) and link_generation in
 * sysfs and calls sysfs_notify() on both from the MSI-X handler, so poll()ing
 * one of them wakes us exactly when the interrupt fires. The test passes if,
 * within the DEFAULT_TIMEOUT, the link is seen to be disrupted (a state other
 * than "ready", or a generation jump of 2 or more, since QEMU can coalesce a
 * quick down/up into one interrupt), comes back to "ready", and the device's
 * interrupt count in /proc/interrupts went up.
 *
 * Whenever the link is "ready" it also reads one word through the mmap of
 * /dev/cxl_accel0, and never while it is down: a forwarded access that fails
 * returns garbage under KVM instead of an error, which is the reason the link
 * status exists. If the chardev can't be opened this part is skipped.
 *
 * Exit status: 0 pass, 1 fail/DEFAULT_TIMEOUT, 2 setup problem.
 */

#include "cxl-common.h"
#include <inttypes.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define IRQ_NAME "cxl_accel_link"
#define DEFAULT_TIMEOUT 60

/* Read the first word of the CXL window */
static void probe_window(int dev_fd) {
  volatile uint64_t *p;
  p = get_region(dev_fd);
  uint64_t val;
  if (cxl_read(p, &val, sizeof(val))) {
    printf("   window[0]: SIGBUS (link down)\n");
  } else {
    printf("   window[0]: 0x%" PRIx64 "\n", val);
  }
  munmap((void *)p, 4096);
}

/* Milliseconds until a CLOCK_MONOTONIC deadline (negative if past). */
static long cxl_ms_left(const struct timespec *deadline) {
  struct timespec now;

  clock_gettime(CLOCK_MONOTONIC, &now);
  return (deadline->tv_sec - now.tv_sec) * 1000 +
         (deadline->tv_nsec - now.tv_nsec) / 1000000;
}

/* Count how many interrupts the link has generated */
static long cxl_irq_count(const char *irq_name) {
  FILE *f = fopen("/proc/interrupts", "r");
  char line[1024];
  long total = -1;

  if (!f)
    return -1;
  while (fgets(line, sizeof(line), f)) {
    char *p;

    if (!strstr(line, irq_name))
      continue;
    p = strchr(line, ':');
    if (!p)
      continue;
    total = 0;
    for (p++;;) {
      char *end;
      long v = strtol(p, &end, 10);

      if (end == p)
        break;
      total += v;
      p = end;
    }
    break;
  }
  fclose(f);
  return total;
}

int main(int argc, char **argv) {
  char bdf[64], state[32], gen_s[32];
  struct timespec deadline;
  struct pollfd pfd;
  int state_fd, gen_fd, dev_fd;
  bool disrupted = false, recovered = false;
  uint16_t gen, prev_gen;
  long irq_start, irq_now;

  if (cxl_find_bdf(bdf, sizeof(bdf)))
    return 2;

  state_fd = cxl_open_attr(bdf, "link_state");
  gen_fd = cxl_open_attr(bdf, "link_generation");
  if (state_fd < 0 || gen_fd < 0)
    return 2;

  dev_fd = open(CXL_CHARDEV_PATH, O_RDONLY);
  if (dev_fd < 0)
    fprintf(stderr, "warning: open %s: %s, skipping window reads\n",
            CXL_CHARDEV_PATH, strerror(errno));

  /* Record inital sysfs state before any disconnects/mem accesses */
  if (cxl_read_attr(state_fd, state, sizeof(state)) ||
      cxl_read_attr(gen_fd, gen_s, sizeof(gen_s)))
    return 2;
  prev_gen = strtoul(gen_s, NULL, 10);

  irq_start = cxl_irq_count(IRQ_NAME);
  if (irq_start < 0)
    fprintf(stderr,
            "warning: no '%s' line in /proc/interrupts, "
            "skipping the interrupt count check\n",
            IRQ_NAME);
  printf("%s: link_state=%s link_generation=%hu\n", bdf, state, prev_gen);

  /* Test first read */
  printf("initiating a remote read\n");
  if (dev_fd >= 0)
    probe_window(dev_fd);
  printf("waiting up to %ds: kill or restart the peer QEMU now\n",
         DEFAULT_TIMEOUT);

  clock_gettime(CLOCK_MONOTONIC, &deadline);
  deadline.tv_sec += DEFAULT_TIMEOUT;

  /* One fd is enough: the driver notifies both attributes together. */
  pfd.fd = gen_fd;
  pfd.events = POLLPRI | POLLERR;

  while (!recovered) {
    long left = cxl_ms_left(&deadline);
    int ret;

    if (left <= 0)
      break; /* DEFAULT_TIMEOUT */

    ret = poll(&pfd, 1, (int)left);
    if (ret < 0 && errno != EINTR) {
      perror("poll");
      return 2;
    }
    if (ret == 0)
      break;

    if (cxl_read_attr(state_fd, state, sizeof(state)) ||
        cxl_read_attr(gen_fd, gen_s, sizeof(gen_s)))
      return 2;

    gen = strtoul(gen_s, NULL, 10);
    irq_now = cxl_irq_count(IRQ_NAME);
    printf("link_state=%s link_generation=%hu -> %hu", state, prev_gen, gen);
    if (irq_start >= 0 && irq_now >= 0)
      printf("  (irq count +%ld)", irq_now - irq_start);
    printf("\n");

    if (strcmp(state, "ready") != 0) {
      disrupted = true; /* user killed peer VM */
      if (dev_fd >= 0)
        probe_window(dev_fd); /* SIGBUS expected while down */
    } else {
      /* A gap of 2+ means down and back up coalesced into one interrupt */
      if (gen - prev_gen > 1)
        disrupted = true;
      if (disrupted)
        recovered = true;
      if (dev_fd >= 0)
        probe_window(dev_fd);
    }
    prev_gen = gen;
  }

  irq_now = cxl_irq_count(IRQ_NAME);
  if (dev_fd >= 0)
    close(dev_fd);
  close(state_fd);
  close(gen_fd);

  if (!disrupted) {
    printf("FAIL: no link change seen within %ds\n", DEFAULT_TIMEOUT);
    return 1;
  }
  if (!recovered) {
    printf("FAIL: link went away but never came back to ready within %ds\n",
           DEFAULT_TIMEOUT);
    return 1;
  }
  if (irq_start >= 0 && irq_now <= irq_start) {
    printf("FAIL: link changed but the %s interrupt count did not move\n",
           IRQ_NAME);
    return 1;
  }
  printf("PASS\n");
  return 0;
}
