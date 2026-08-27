// cxl_accel_reg_test.c
#include <fcntl.h>
#include <stdlib.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <linux/limits.h>

#define REGION_SIZE           (256UL * 1024 * 1024)

#define PCI_EXT_CAP_ID_DVSEC  0x23
#define PCI_DVSEC_HEADER1     0x4
#define PCI_DVSEC_HEADER2     0x8
#define PCI_DVSEC_HEADER1_LEN(x) (((x) >> 20) & 0xfff)
#define CXL_VENDOR_ID         0x1e98
 
#define CXL_DVSEC_PCIE_DEVICE 0
#define CXL_DVSEC_CAP_OFFSET  0xA
#define CXL_DVSEC_CTRL_OFFSET 0xC
#define CXL_DVSEC_RANGE_SIZE_HIGH(i) (0x18 + (i) * 0x10)
#define CXL_DVSEC_RANGE_SIZE_LOW(i)  (0x1C + (i) * 0x10)
#define CXL_DVSEC_RANGE_BASE_HIGH(i) (0x20 + (i) * 0x10)
#define CXL_DVSEC_RANGE_BASE_LOW(i)  (0x24 + (i) * 0x10)

#define CXL_DVSEC_REG_LOCATOR         8
#define CXL_DVSEC_REG_LOCATOR_BLOCK1  0xC
#define CXL_REGLOC_BIR_MASK           0x7
#define CXL_REGLOC_BLOCK_ID_MASK      0xff00
#define CXL_REGLOC_BLOCK_OFF_LOW_MASK 0xffff0000u
#define CXL_REGLOC_RBI_COMPONENT      1

static uint32_t cfg_read32(int fd, off_t pos)
{
  uint32_t v = 0;
  if (pread(fd, &v, 4, pos) != 4)
    return 0xffffffff;
  return v;
}

/* Walk the PCIe extended capability list, calling cb() on every DVSEC found. */
static void for_each_dvsec(int cfgfd, void (*cb)(int cfgfd, off_t pos, uint16_t vid, uint16_t id))
{
  off_t pos = 0x100;
  int guard;
  for (guard = 0; pos && guard < 256; guard++) {
    uint32_t hdr = cfg_read32(cfgfd, pos);
    uint16_t cap_id = hdr & 0xffff;
    off_t next = (hdr >> 20) & 0xffc;

    if (hdr == 0xffffffff || cap_id == 0)
      break;

    if (cap_id == PCI_EXT_CAP_ID_DVSEC) {
      uint32_t h1 = cfg_read32(cfgfd, pos + PCI_DVSEC_HEADER1);
      uint32_t h2 = cfg_read32(cfgfd, pos + PCI_DVSEC_HEADER2);
      uint16_t vid = h1 & 0xffff;
      uint16_t id = h2 & 0xffff;
      cb(cfgfd, pos, vid, id);
    }

    pos = next;
  }
}

static void dump_pcie_device_dvsec(int cfgfd, off_t pos)
{
  uint16_t cap = cfg_read32(cfgfd, pos + CXL_DVSEC_CAP_OFFSET) & 0xffff;
  uint16_t ctrl = cfg_read32(cfgfd, pos + CXL_DVSEC_CTRL_OFFSET) & 0xffff;
  uint32_t size_hi = cfg_read32(cfgfd, pos + CXL_DVSEC_RANGE_SIZE_HIGH(0));
  uint32_t size_lo = cfg_read32(cfgfd, pos + CXL_DVSEC_RANGE_SIZE_LOW(0));
  uint32_t base_hi = cfg_read32(cfgfd, pos + CXL_DVSEC_RANGE_BASE_HIGH(0));
  uint32_t base_lo = cfg_read32(cfgfd, pos + CXL_DVSEC_RANGE_BASE_LOW(0));
  printf("CXL PCIe-Device DVSEC @0x%lx:\n", (long)pos);
  printf("  cap=0x%04x (mem_capable=%d hdm_count=%d)\n",
         cap, !!(cap & (1 << 2)), (cap >> 4) & 0x3);
  printf("  ctrl=0x%04x (mem_enable=%d)\n", ctrl, !!(ctrl & (1 << 2)));
  printf("  range0 size=0x%08x%08x base=0x%08x%08x\n",
         size_hi, size_lo & 0xf0000000, base_hi, base_lo & 0xf0000000);
}

/* Returns the resourceN index and byte offset of the component reg block. 
static int find_component_regblock(int cfgfd, off_t dvsec_pos, int *bar, uint64_t *offset)
{
  uint32_t reg_lo = cfg_read32(cfgfd, dvsec_pos + CXL_DVSEC_REG_LOCATOR_BLOCK1);
  uint32_t reg_hi = cfg_read32(cfgfd, dvsec_pos + CXL_DVSEC_REG_LOCATOR_BLOCK1 + 4);
  uint8_t block_id = (reg_lo & CXL_REGLOC_BLOCK_ID_MASK) >> 8;

  if (block_id != CXL_REGLOC_RBI_COMPONENT)
    return -1;

  *bar = reg_lo & CXL_REGLOC_BIR_MASK;
  *offset = ((uint64_t)reg_hi << 32) | (reg_lo & CXL_REGLOC_BLOCK_OFF_LOW_MASK);
  return 0;
} */

static int find_component_regblock(int cfgfd, off_t dvsec_pos, int *bar, uint64_t *offset)
{
  uint32_t hdr1 = cfg_read32(cfgfd, dvsec_pos + PCI_DVSEC_HEADER1);
  uint32_t regloc_size = PCI_DVSEC_HEADER1_LEN(hdr1);
  int regblocks = (regloc_size - CXL_DVSEC_REG_LOCATOR_BLOCK1) / 8;
  off_t entry = dvsec_pos + CXL_DVSEC_REG_LOCATOR_BLOCK1;

  for (int i = 0; i < regblocks; i++, entry += 8) {
    uint32_t reg_lo = cfg_read32(cfgfd, entry);
    uint32_t reg_hi = cfg_read32(cfgfd, entry + 4);
    uint8_t block_id = (reg_lo & CXL_REGLOC_BLOCK_ID_MASK) >> 8;

    if (block_id != CXL_REGLOC_RBI_COMPONENT)
            continue;

    *bar = reg_lo & CXL_REGLOC_BIR_MASK;
    *offset = ((uint64_t)reg_hi << 32) | (reg_lo & CXL_REGLOC_BLOCK_OFF_LOW_MASK);
    return 0;
  }

  return -1;
}

static void dump_component_regs(const char *sysfs_dir, int bar, uint64_t offset)
{
  char path[256];
  long page = sysconf(_SC_PAGESIZE);
  off_t map_off = offset & ~(page - 1);
  off_t map_delta = offset - map_off;
  size_t map_len = 4096 + map_delta;
  int fd;
  void *p;

  snprintf(path, sizeof(path), "%s/resource%d", sysfs_dir, bar);
  fd = open(path, O_RDONLY);
  if (fd < 0) {
    perror("open resourceN");
    return;
  }

  p = mmap(NULL, map_len, PROT_READ, MAP_SHARED, fd, map_off);
  if (p == MAP_FAILED) {
    perror("mmap resourceN (needs root; may be exclusive to a driver)");
    close(fd);
    return;
  }

  printf("Component registers @ %s bar=%d off=0x%lx:\n",
         path, bar, (unsigned long)offset);
  unsigned char *regs = (unsigned char *)p + map_delta;
  for (int i = 0; i < 0x20; i += 4) {
    uint32_t v;
    memcpy(&v, regs + i, 4);
    printf("  +0x%02x: 0x%08x\n", i, v);
  }

  munmap(p, map_len);
  close(fd);
}

struct dvsec_ctx {
  int cfgfd;
  const char *sysfs_dir;
};

static struct dvsec_ctx g_ctx;
static void dvsec_cb(int cfgfd, off_t pos, uint16_t vid, uint16_t id)
{
  if (vid != CXL_VENDOR_ID)
    return;

  if (id == CXL_DVSEC_PCIE_DEVICE) {
    dump_pcie_device_dvsec(cfgfd, pos);
  } else if (id == CXL_DVSEC_REG_LOCATOR) {
    int bar;
    uint64_t offset;

    printf("CXL Register Locator DVSEC @0x%lx\n", (long)pos);
    if (find_component_regblock(cfgfd, pos, &bar, &offset) == 0)
      dump_component_regs(g_ctx.sysfs_dir, bar, offset + 0x1000);
  }
}
int main(void)
{
  char sysfs_dir[PATH_MAX], cfg_path[PATH_MAX];
  ssize_t n;
  int cfgfd, fd;
  void *p;
  /* Resolve the PCI sysfs directory bound to /dev/cxl_accel0. */
  if (!realpath("/sys/class/misc/cxl_accel0/device", sysfs_dir)) {
      perror("realpath device symlink");
      return 1;
  }
  g_ctx.sysfs_dir = sysfs_dir;

  snprintf(cfg_path, sizeof(cfg_path), "%s/config", sysfs_dir);
  cfgfd = open(cfg_path, O_RDONLY);
  if (cfgfd < 0) {
    perror("open config");
    return 1;
  }
  for_each_dvsec(cfgfd, dvsec_cb);
  close(cfgfd);

  /* Original region readback test. */
  fd = open("/dev/cxl_accel0", O_RDWR);
  if (fd < 0) { perror("open"); return 1; }

  p = mmap(NULL, REGION_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  if (p == MAP_FAILED) { perror("mmap"); return 1; }

  memset(p, 0xa5, 4096);
  if (((unsigned char *)p)[0] != 0xa5 ||
      ((unsigned char *)p)[4095] != 0xa5) {
    fprintf(stderr, "readback mismatch\n");
    return 1;
  }
  printf("cxl-accel device memory readback OK\n");

  munmap(p, REGION_SIZE);
  close(fd);
  return 0;
}
