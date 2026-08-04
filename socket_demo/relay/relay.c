#include <linux/vm_sockets.h>
#include <sys/socket.h>
#include <pthread.h>
#include <unistd.h>
#include <stdlib.h>
#include <stdio.h>
#include <poll.h>
#include "cxl-common.h"

/*
Relay process to be run on host machine, since vsock only works between host/guest
The communication pattern should look like:

                           vsock                        vsock
cxl_host (QEMU VM 1) <-------------> relay (host) <-------------> cxl_device (QEMU VM 2)
*/

// Poll both of our servers for incoming requests
int await_messages(const int* socket_fds, const int num_fds) {
	int poll_res = 0;
	struct pollfd fds[num_fds];
	for (int i = 0; i < num_fds; i++) {
		fds[i].fd = socket_fds[i],
		fds[i].events = POLLIN;
	}

    poll_res = poll(fds, num_fds, -1);
    if (poll_res < 0) {
        perror("poll");
        return -1;
    }
    for (int i = 0; i < num_fds; i++) { 
        if (fds[i].revents & POLLIN) {
            return fds[i].fd;
        }
    }

	return -1; // unreachable?
}

int main(void) {
    // Start servers to listen for incoming requests
    int device_fd = -1, host_fd = -1, listen_fd = -1, relay_fd = -1;
    int ret = -1;
    device_fd = vsock_listen(CXL_DEVICE_PORT);
    host_fd = vsock_listen(CXL_HOST_PORT);

    if (device_fd < 0 || host_fd < 0) {
        goto done;
    }

    // TODO: Under what circumstances can we exit out of this loop?
    // My suggestion is to implement an OP_SHUTDOWN, which can be sent by device or host
    // Since we already parse the cxl_msg in the event loop, we can just check the opcode for when to quit
    while (1) { // event loop
        // Wait for both VMs to connect in on their respective ports
        int socket_fds[2] = {device_fd, host_fd};
        int fd_to_accept = await_messages(&socket_fds[0], 2);
        listen_fd = accept(fd_to_accept, NULL, NULL);
        if (listen_fd < 0) {
            goto done;
        }

        if (fd_to_accept == device_fd) {
            printf("Accepting request from device\n");
        }
        else {
            printf("Accepting request from host\n");
        }

        struct cxl_msg msg;
        ret = cxl_recv_msg(listen_fd, &msg);
        if (ret < 0) {
            printf("Failed to receive message\n");
            goto done;
        }

        __builtin_dump_struct(&msg, printf);

        if (fd_to_accept == device_fd) {
            relay_fd = vsock_connect(CXL_HOST_CID, CXL_HOST_PORT);
        }
        else {
            relay_fd = vsock_connect(CXL_DEVICE_CID, CXL_DEVICE_PORT);
        }

        if (relay_fd < 0) {
            goto done;
        }

        ret = cxl_send_msg(relay_fd, &msg.hdr, &msg.data[0]);
        if (ret < 0) {
            goto done;
        }

        close(listen_fd);
        close(relay_fd);	
    }

    // No need to close accept_fd since it aliases either device/host fd
    done:
        if (listen_fd >= 0) close(listen_fd);
        if (relay_fd >= 0) close(relay_fd);
        if (device_fd >= 0) close(device_fd);
        if (host_fd >= 0) close(host_fd);
	
    return ret;
}
