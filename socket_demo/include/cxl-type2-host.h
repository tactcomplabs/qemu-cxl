#ifndef CXL_TYPE2_HOST_H
#define CXL_TYPE2_HOST_H

#include "cxl-common.h"

/* Server: field incoming D2H requests from the device */
static int start_d2h_server(void) {
    return vsock_listen(D2H_SERVER_PORT);
}

/* Client: initiate an H2D request to the device */
static int open_h2d_socket(void) {
    return vsock_connect(DEVICE_CID, H2D_SERVER_PORT);
}

/* Send request from host to device */
int make_h2d_request(char* host_mem, const struct cxl_msg_hdr* hdr, int d2h_fd);

/* Fulfill request from device */
int fulfill_d2h_request(char* host_mem, const struct cxl_msg* req);

#endif