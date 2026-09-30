// cxl_traffic_device.c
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

int main(void)
{
  char sysfs_dir[PATH_MAX], cfg_path[PATH_MAX];
  ssize_t n;
  int cfgfd, fd;
  // volatile to acknowledge data can change via other sources (the peers)
  volatile void *p;
  // Resolve the PCI sysfs directory bound to /dev/cxl_accel0. 
  if (!realpath("/sys/class/misc/cxl_accel0/device", sysfs_dir)) {
      perror("realpath device symlink");
      return 1;
  }

  // Original region readback test
  fd = open("/dev/cxl_accel0", O_RDWR);
  if (fd < 0) { perror("open"); return 1; }

  int incorrect = 0;

  p = mmap(NULL, REGION_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  if (p == MAP_FAILED) { perror("mmap"); return 1; }

  volatile uint64_t * data_array = (volatile uint64_t *) p;
  // does NOT cover whole range yet
  for (int i=0; i<32; i++) {
    data_array[i] = 1 << i;
  }
  for (int i=0; i<32; i++) {
    if (data_array[i] != (1 << i)) {
      incorrect++;
      printf("index %d readback is incorrect: %x\n", i, data_array[i]);
    }
  }
  // read back from the peer, then the peer sends and WE read back? how do the regions match up?

  if (incorrect) {
    printf ("Error: cxl-accel device memory readback incorrect\n");
  } else {
    printf("cxl-accel device memory readback OK\n");
  }

  munmap(p, REGION_SIZE);
  close(fd);
  return 0;
}
