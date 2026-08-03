#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <linux/vm_sockets.h>
#include "cxl-type2-host.h"

int make_h2d_request(char* host_mem, const struct cxl_msg_hdr* hdr, int d2h_fd) {
    int device_fd = open_h2d_socket();
    if (device_fd < 0) {
        return -1;
    }

    // data* has two purposes, depending on hdr->opcode
    // If hdr->opcode == OP_READ, the requested cache line will be written to data*
    // Else, it holds the cache line that will be sent to the device
    int ret, server_fd, resp_fd;
    char* data = host_mem + hdr->line_idx * CACHE_LINE_SIZE;

    if (hdr->opcode == OP_READ) {
        ret = cxl_send_msg(device_fd, hdr, NULL);
        if (ret < 0) {
            goto close_device;
        }

        // Expecting completion, listen on server to receive device response
        int resp_fd = accept(d2h_fd, NULL, NULL);
        if (resp_fd < 0)
        {
            goto close_device;
        }

        struct cxl_msg resp;
        ret = cxl_recv_msg(resp_fd, &resp);
        if (ret < 0)
        {
            goto close_all;
        }

        ret = fulfill_d2h_request(host_mem, &resp);
    }
    else {
        // Writes and completions are fire-and-forget
        ret = cxl_send_msg(device_fd, hdr, data);
        if (ret < 0) {
            goto close_device;
        }
    }

    // Close sockets in case of intermediate error
    close_all:
        close(resp_fd);
    close_device:
        close(device_fd);
        return -1;

    close(resp_fd);
    close(device_fd);
    return 0;
}

int fulfill_d2h_request(char* host_mem, const struct cxl_msg *msg) {
    switch (msg->hdr.opcode) {
        case OP_READ:
            const char *data = host_mem + msg->hdr.line_idx * CACHE_LINE_SIZE;
            const struct cxl_msg_hdr resp = {
                .opcode = OP_COMPLETION,
                .tag = msg->hdr.tag,
                .line_idx = msg->hdr.line_idx,
                .status = STATUS_OK,
                .payload_len = CACHE_LINE_SIZE
            };
            int h2d_fd = open_h2d_socket();
            int ret = cxl_send_msg(h2d_fd, &resp, data);
            close(h2d_fd);
            if (ret < 0) {
                return -1;
            }
            break;
        case OP_WRITE:
        case OP_COMPLETION:
            // TODO: Establish behavior for where the results of a D2H read goes
            // Right now, it goes in the device memory at the same address
            // This probably isn't what we want- a separate buffer would be best
            memcpy(host_mem + msg->hdr.line_idx * CACHE_LINE_SIZE,
                msg->data, CACHE_LINE_SIZE);
            break;
        default:
            return -1;
    }

    return 0;
}
