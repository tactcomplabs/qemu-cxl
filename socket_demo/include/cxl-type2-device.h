#ifndef CXL_TYPE2_DEVICE_H
#define CXL_TYPE2_DEVICE_H

#include "cxl-common.h"

/* Server: field incoming H2D requests from the host */
static int start_h2d_server(void) {
    return vsock_listen(CXL_DEVICE_PORT);
}

/* Client: initiate a D2H request to the host */
static int open_d2h_socket(void) {
    return vsock_connect(HOST_CID, CXL_DEVICE_PORT);
}

/* Send request from device to host */
int make_d2h_request(char* host_mem, const struct cxl_msg_hdr* hdr, int h2d_fd);

/* Execute request from host */
int fulfill_h2d_request(char *device_mem, const struct cxl_msg *msg);

#endif