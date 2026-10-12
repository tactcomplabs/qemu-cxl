/*
 * Shared helpers for the cxl-accel guest tests.
 *
 * Header-only: include it from exactly one translation unit per test binary.
 *
 * cxl_read()/cxl_write() access the mmap of /dev/cxl_accel0 safely. If the
 * peer link is down the driver makes the access raise SIGBUS; a bad mapping
 * raises SIGSEGV. Both are caught and reported as a nonzero return instead of
 * killing the process. The handlers are installed automatically before main().
 *
 * Also here: sysfs/procfs helpers for finding the bound device, reading its
 * attributes and counting its interrupts.
 */

#ifndef CXL_COMMON_H
#define CXL_COMMON_H

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <setjmp.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define REGION_SIZE (256UL * 1024 * 1024)

#define CXL_DRIVER_DIR "/sys/bus/pci/drivers/cxl_accel_native_pci"
#define CXL_CHARDEV_PATH "/dev/cxl_accel0"
#define CXL_LOCAL_CHARDEV_PATH "/dev/cxl_accel_local0"
#define CXL_UNUSED __attribute__((unused))

/* ---- Fault-safe window access ------------------------------------------ */

static __thread sigjmp_buf cxl_jmp;
static __thread volatile sig_atomic_t cxl_armed;

static void cxl_fault_handler(int sig, siginfo_t *si, void *ctx) {
  (void)si;
  (void)ctx;
  if (cxl_armed)
    siglongjmp(cxl_jmp, 1);
  /* Not a fault from cxl_read/cxl_write: restore default action and re-raise */
  signal(sig, SIG_DFL);
  raise(sig);
}

/* Install the SIGBUS/SIGSEGV handlers; idempotent, runs before main(). */
__attribute__((constructor)) static void cxl_install_handlers(void) {
  struct sigaction sa;

  memset(&sa, 0, sizeof(sa));
  sa.sa_sigaction = cxl_fault_handler;
  sa.sa_flags = SA_SIGINFO | SA_NODEFER;
  sigemptyset(&sa.sa_mask);
  sigaction(SIGBUS, &sa, NULL);
  sigaction(SIGSEGV, &sa, NULL);
}

/* Largest naturally-aligned access (8/4/2/1) usable at addr with len left. */
static inline size_t cxl_chunk(uintptr_t addr, size_t len) {
  size_t sz = 8;

  while (sz > 1 && ((addr & (sz - 1)) || len < sz))
    sz >>= 1;
  return sz;
}

/*
 * Copy n bytes from device memory p into buf. Returns 0 iff every access
 * succeeded; -1 on SIGBUS/SIGSEGV or invalid arguments (buf is then partial).
 * Accesses are issued as naturally aligned loads, so each is one MMIO op.
 */
CXL_UNUSED static int cxl_read(const volatile void *p, void *buf, size_t n) {
  const volatile uint8_t *src = p;
  uint8_t *dst = buf;
  size_t off = 0;

  if (n == 0)
    return 0;
  if (!p || !buf)
    return -1;

  if (sigsetjmp(cxl_jmp, 1)) {
    cxl_armed = 0;
    return -1;
  }
  cxl_armed = 1;
  while (off < n) {
    size_t sz = cxl_chunk((uintptr_t)(src + off), n - off);

    switch (sz) {
    case 8: {
      uint64_t v = *(const volatile uint64_t *)(src + off);
      memcpy(dst + off, &v, 8);
      break;
    }
    case 4: {
      uint32_t v = *(const volatile uint32_t *)(src + off);
      memcpy(dst + off, &v, 4);
      break;
    }
    case 2: {
      uint16_t v = *(const volatile uint16_t *)(src + off);
      memcpy(dst + off, &v, 2);
      break;
    }
    default:
      dst[off] = *(const volatile uint8_t *)(src + off);
    }
    off += sz;
  }
  cxl_armed = 0;
  return 0;
}

/*
 * Copy n bytes from buf to device memory p. Returns 0 iff every access
 * succeeded; -1 on SIGBUS/SIGSEGV or invalid arguments.
 */
CXL_UNUSED static int cxl_write(volatile void *p, const void *buf, size_t n) {
  volatile uint8_t *dst = p;
  const uint8_t *src = buf;
  size_t off = 0;

  if (n == 0)
    return 0;
  if (!p || !buf)
    return -1;

  if (sigsetjmp(cxl_jmp, 1)) {
    cxl_armed = 0;
    return -1;
  }
  cxl_armed = 1;
  while (off < n) {
    size_t sz = cxl_chunk((uintptr_t)(dst + off), n - off);

    switch (sz) {
    case 8: {
      uint64_t v;
      memcpy(&v, src + off, 8);
      *(volatile uint64_t *)(dst + off) = v;
      break;
    }
    case 4: {
      uint32_t v;
      memcpy(&v, src + off, 4);
      *(volatile uint32_t *)(dst + off) = v;
      break;
    }
    case 2: {
      uint16_t v;
      memcpy(&v, src + off, 2);
      *(volatile uint16_t *)(dst + off) = v;
      break;
    }
    default:
      *(volatile uint8_t *)(dst + off) = src[off];
    }
    off += sz;
  }
  cxl_armed = 0;
  return 0;
}

/* ---- sysfs / procfs helpers -------------------------------------------- */

/* Find the BDF of the device bound to the driver. Returns 0 on success. */
CXL_UNUSED static int cxl_find_bdf(char *bdf, size_t len) {
  DIR *d = opendir(CXL_DRIVER_DIR);
  struct dirent *e;
  int found = 0;

  if (!d) {
    perror("opendir " CXL_DRIVER_DIR);
    return -1;
  }
  while ((e = readdir(d))) {
    /* Bound devices show up as symlinks named like 0000:35:00.0 */
    if (strlen(e->d_name) > 4 && e->d_name[4] == ':') {
      snprintf(bdf, len, "%s", e->d_name);
      found = 1;
      break;
    }
  }
  closedir(d);
  if (!found)
    fprintf(stderr, "no device bound to cxl_accel_native_pci\n");
  return found ? 0 : -1;
}

/* Open /sys/bus/pci/devices/<bdf>/<name> read-only; returns fd or -1. */
CXL_UNUSED static int cxl_open_attr(const char *bdf, const char *name) {
  char path[256];
  int fd;

  snprintf(path, sizeof(path), "/sys/bus/pci/devices/%s/%s", bdf, name);
  fd = open(path, O_RDONLY);
  if (fd < 0) {
    fprintf(stderr, "open %s: %s\n", path, strerror(errno));
    if (errno == ENOENT)
      fprintf(stderr, "  (QEMU without the link status register, or an old "
                      "cxl_accel_native_pci module?)\n");
  }
  return fd;
}

/* Re-read an attribute from the start; this also re-arms sysfs polling. */
CXL_UNUSED static int cxl_read_attr(int fd, char *buf, size_t len) {
  ssize_t n = pread(fd, buf, len - 1, 0);

  if (n < 0) {
    perror("read attribute");
    return -1;
  }
  buf[n] = '\0';
  buf[strcspn(buf, "\n")] = '\0';
  return 0;
}

/* Get pointer to region from open()'s fd */
static inline volatile void *get_region(int fd) {
  volatile void *p;
  p = mmap(NULL, REGION_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  if (p == MAP_FAILED) {
    perror("mmap");
  }
  return p;
}

/* Undo get_region(). */
static inline void put_region(volatile void *p) {
  munmap((void *)p, REGION_SIZE);
}

/* open() a chardev read/write, printing the error on failure; fd or -1. */
static inline int cxl_open_dev(const char *path) {
  int fd = open(path, O_RDWR);

  if (fd < 0)
    fprintf(stderr, "open %s: %s\n", path, strerror(errno));
  return fd;
}

/* Resolve the PCI sysfs directory bound to /dev/cxl_accel0; 0 on success. */
static inline int cxl_sysfs_dir(char *out, size_t len) {
  char resolved[4096];

  if (!realpath("/sys/class/misc/cxl_accel0/device", resolved)) {
    perror("realpath device symlink");
    return -1;
  }
  snprintf(out, len, "%s", resolved);
  return 0;
}
#endif /* CXL_COMMON_H */
