// cxl_traffic_host.c
#include <fcntl.h>
#include <linux/limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define REGION_SIZE (256UL * 1024 * 1024)

int main(void) {
  ssize_t n;
  int fd;
  // volatile to acknowledge data can change via other sources (the peers)
  volatile void *p;

  int incorrect = 0;

  fd = open("/dev/cxl_accel_local0", O_RDWR);
  if (fd < 0) {
    perror("open");
    return 1;
  }

  p = mmap(NULL, REGION_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  if (p == MAP_FAILED) {
    perror("mmap");
    return 1;
  }

  // read from local store where peer should have written
  volatile uint64_t *data_array = (volatile uint64_t *)p;
  for (int i = 0; i < 32; i++) {
    if (data_array[i] != (1 << i)) {
      incorrect++;
      printf("index %d readback is incorrect: %lu\n", i, data_array[i]);
    }
  }

  if (incorrect) {
    printf("Error: local store readback incorrect\n");
  } else {
    printf("cxl-accel local store readback OK\n");
  }

  munmap((void*) p, REGION_SIZE);
  close(fd);
  return 0;
}
