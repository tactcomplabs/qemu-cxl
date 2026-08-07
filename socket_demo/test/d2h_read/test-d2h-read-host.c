#include <assert.h>
#include <stdlib.h>
#include "cxl-type2-host.h"

int main() {
    int d2h_fd = start_d2h_server();
    char* host_mem = calloc(CACHE_NUM_LINES, CACHE_LINE_SIZE);

    // Set the 12th cache line to an interesting value
    memset(host_mem + 12 * CACHE_LINE_SIZE, 42, CACHE_LINE_SIZE);
    
    // Test 1: D2H read
    int device_fd = await_message(d2h_fd);
    struct cxl_msg msg;
    int ret = cxl_recv_msg(device_fd, &msg);
    if (ret < 0) {
        return -1;
    }

    // Was the read request successfully parsed?
    assert(msg.hdr.opcode == OP_READ);
    assert(msg.hdr.tag == 1);
    assert(msg.hdr.line_idx == 12);

    ret = fulfill_d2h_request(host_mem, &msg);
    if (ret < 0) {
        return -1;
    }

    return 0;
}