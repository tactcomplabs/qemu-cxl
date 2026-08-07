#ifndef CXL_COMMON_H
#define CXL_COMMON_H

#include <stdint.h>
#include <errno.h>
#include <string.h>
#include <stdio.h>
#include <unistd.h>
#include <linux/vm_sockets.h>
#include <sys/socket.h>
#include <poll.h>

/* CID for host and device, defined in QEMU VM invocation */
#define HOST_CID       2
#define CXL_HOST_CID   3
#define CXL_DEVICE_CID 4

/* Ports reserved for D2H and H2D servers */
#define CXL_HOST_PORT 1234
#define CXL_DEVICE_PORT 5678

/* Cache dimensions 
 * Both device and host have identical caches
 * Direct-mapped cache, represented as a raw array of char's
*/
#define CACHE_LINE_SIZE (1 << 16) // 64 KB
#define CACHE_NUM_LINES 32

/* Opcodes */
#define OP_READ        0x00
#define OP_WRITE       0x01
#define OP_COMPLETION  0x02

/* Status codes for OP_COMPLETION */
#define STATUS_OK      0x00
#define STATUS_ERR_OOB 0x01   /* line_idx out of bounds */
#define STATUS_ERR_IO  0x02   /* internal device error  */

/* Parameters for socket connection retries */
#define CONN_MAX_ATTEMPTS 5
#define CONN_RETRY_DELAY_S 1

/*
 * Fixed 8-byte wire header. Always transmitted first.
 * Followed immediately by `payload_len` bytes of cache line data.
 *
 * Field validity by opcode:
 *   opcode      — always valid
 *   tag         — always valid (echoed in COMPLETION to match request)
 *   line_idx    — always valid (echoed in COMPLETION)
 *   status      — valid only in COMPLETION; set to 0x00 in requests
 *   payload_len — always valid; always 0 or CACHE_LINE_SIZE
 */
struct cxl_msg_hdr {
    uint8_t  opcode;        /* OP_READ / OP_WRITE / OP_COMPLETION         */
    uint8_t  tag;           /* request tag, echoed in completion [0-255]  */
    uint8_t  line_idx;      /* cache line index [0,CACHE_NUM_LINES)            */
    uint8_t  status;        /* STATUS_OK / STATUS_ERR_* (completion only) */
    uint32_t payload_len;   /* 0 or CACHE_LINE_SIZE                       */
} __attribute__((packed)); 

typedef struct cxl_msg {
    struct cxl_msg_hdr hdr;
    char               data[CACHE_LINE_SIZE];  /* valid iff hdr.payload_len > 0 */
} cxl_msg;

/*
 * Reliable send: retries until exactly `len` bytes are written.
 * Returns 0 on success, -1 on error (errno set).
 */
static int send_all(int fd, const void* buf, size_t len) {
    const char* p = buf;
    while (len > 0) {
        ssize_t bytes_sent = send(fd, p, len, MSG_NOSIGNAL);
        if (bytes_sent <= 0) return -1;
        p   += bytes_sent;
        len -= bytes_sent;
    }
    return 0;
}

/*
 * Reliable recv: retries until exactly `len` bytes are read.
 * Returns 0 on success, -1 on error/EOF.
 */
static int recv_all(int fd, void* buf, size_t len) {
    char* p = buf;
    while (len > 0) {
        ssize_t bytes_recv = recv(fd, p, len, 0);
        if (bytes_recv <= 0) return -1;   /* peer closed, but still expecting data */
        p   += bytes_recv;
        len -= bytes_recv;
    }
    return 0;
}

/* Send a message. data may be NULL if hdr->payload_len == 0. */
static int cxl_send_msg(int fd, const struct cxl_msg_hdr *hdr, const char* data) {
    if (send_all(fd, hdr, sizeof(*hdr)) < 0) {
        return -1; /* propogate error */
    }

    if (hdr->payload_len == 0 || data == NULL) {
	    return 0; /* write request- no need to send data */
    }
    return send_all(fd, data, hdr->payload_len);
}

/*
 * Receive a message.
 * `msg->data` is populated only when payload_len == CACHE_LINE_SIZE.
 * Returns 0 on success, -1 on error.
 */
static int cxl_recv_msg(int fd, struct cxl_msg *msg) {
    if (recv_all(fd, &msg->hdr, sizeof(msg->hdr)) < 0)
        return -1; /* propogate error */

    if (msg->hdr.payload_len == 0) {
	    return 0; /* received OP_READ, no need to touch msg->data */
    }

    // Only allow read/writes of a single cache line
    if (msg->hdr.payload_len != CACHE_LINE_SIZE) {
        errno = EPROTO;
        return -1;
    }
    
    // Requested line is OOB
    if (msg->hdr.line_idx >= CACHE_NUM_LINES) {
        errno = EPROTO;
        return -1;
    }

    return recv_all(fd, msg->data, msg->hdr.payload_len);
}

/*
 * Establish a connection over vsock to peer with specified CID/port
 * Returns connected fd on success, -1 on failure
*/
static int vsock_connect(unsigned cid, unsigned port) {
    const struct sockaddr_vm addr = {
        .svm_family = AF_VSOCK,
        .svm_cid    = cid,
        .svm_port   = port,
    };

    printf("Connecting to CID %u on port %u\n", cid, port);

    for (int i = 1; i <= CONN_MAX_ATTEMPTS; i++) {
        int fd = socket(AF_VSOCK, SOCK_STREAM, 0);
        if (fd < 0) {
            perror("socket");
            return -1;   /* AF_VSOCK unavailable — no point retrying */
        }

        if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
            return fd;   /* success */
        }

        int saved_errno = errno;
        close(fd);       /* must close and reopen between attempts */

        if (saved_errno == ECONNRESET || saved_errno == ENODEV) {
            /* Server not ready yet — retry */
            fprintf(stderr, "vsock_connect: cid=%u port=%u not ready, "
                    "retrying (%d/%d)...\n",
                    cid, port, i, CONN_MAX_ATTEMPTS);
            sleep(CONN_RETRY_DELAY_S);
            continue;
        }

        /* Any other error is unrecoverable */
        errno = saved_errno;
        perror("connect");
        return -1;
    }

    fprintf(stderr, "vsock_connect: cid=%u port=%u unreachable after "
            "%d attempts\n", cid, port, CONN_MAX_ATTEMPTS);
    errno = ETIMEDOUT;
    return -1;
}

/*
 * Open a vsock server socket, bind, and listen
 * Returns the listening fd on success, -1 on failure
 * Caller must call await_message() on the returned fd
 */
static int vsock_listen(unsigned port) {
    int fd = socket(AF_VSOCK, SOCK_STREAM | SOCK_NONBLOCK, 0);
    if (fd < 0) {
        perror("socket");
        return -1;
    }

    const struct sockaddr_vm addr = {
        .svm_family = AF_VSOCK,
        .svm_cid    = VMADDR_CID_ANY,
        .svm_port   = port,
    };

    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        perror("bind");
        close(fd);
        return -1;
    }

    if (listen(fd, 1) < 0) {
        perror("listen");
        close(fd);
        return -1;
    }

    printf("vsock server listening on port %u\n", port);
    return fd;
}


/*
 * Polls file descriptor associated with server socket
 * If a write request is found, open a new socket with accept() and return new fd
 * Return -1 otherwise
 */
static int await_message(int fd) {
    struct pollfd fds[1];
    fds[0].fd = fd;
    fds[0].events = POLLIN; // look for write requests
    int res = poll(fds, 1, -1 /* wait indefinitely */);
    if (res < 0) {
        perror("poll");
        return -1;
    }
    if (fds[0].revents & POLLIN) {
        // poll() found an incoming write, accept and open new socket
        return accept(fd, NULL, NULL);
    }
    return -1;
}

#endif /* cxl_common_h */
