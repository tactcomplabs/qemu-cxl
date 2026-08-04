#include <assert.h>
#include <stdlib.h>
#include "cxl-type2-device.h"

int main() {
    int h2d_fd = start_h2d_server();
    char* device_mem = calloc(CACHE_NUM_LINES, CACHE_LINE_SIZE);
    // Test 1: D2H read
    const struct cxl_msg_hdr read_msg = {
        .opcode = OP_READ,
        .tag = 1,
        .line_idx = 12
    };
    int ret = make_d2h_request(device_mem, &read_msg, h2d_fd);
    if (ret < 0) {
        return -1;
    }

    // Did the read populate our cache line?
    char* base = device_mem + read_msg.line_idx * CACHE_LINE_SIZE;
    for (int i = 0; i < CACHE_LINE_SIZE; i++) {
        assert(*base == 42);
        base++;
    }


    free(device_mem);
    return 0;
}