#include "PodStdio.h"
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <unistd.h>

int pod_receive_stdio(int socket_fd, int fds[3]) {
    char marker = 0;
    struct iovec iov = { .iov_base = &marker, .iov_len = 1 };
    union {
        struct cmsghdr alignment;
        char bytes[CMSG_SPACE(3 * sizeof(int))];
    } control;
    struct msghdr msg = {
        .msg_iov = &iov, .msg_iovlen = 1,
        .msg_control = control.bytes, .msg_controllen = sizeof(control.bytes)
    };
    ssize_t size;
    do {
        size = recvmsg(socket_fd, &msg, 0);
    } while (size < 0 && errno == EINTR);
    if (size < 0) return -1;
    int count = 0;
    int valid = size == 1 && marker == 'F' && !(msg.msg_flags & MSG_CTRUNC);
    for (struct cmsghdr *c = CMSG_FIRSTHDR(&msg); c; c = CMSG_NXTHDR(&msg, c)) {
        if (c->cmsg_level != SOL_SOCKET || c->cmsg_type != SCM_RIGHTS ||
            c->cmsg_len < CMSG_LEN(0)) {
            valid = 0;
            continue;
        }
        size_t n = (c->cmsg_len - CMSG_LEN(0)) / sizeof(int);
        for (size_t i = 0; i < n; ++i) {
            int fd;
            memcpy(&fd, CMSG_DATA(c) + i * sizeof(int), sizeof(fd));
            if (count < 3) {
                fds[count++] = fd;
                if (fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) valid = 0;
            } else {
                close(fd);
                valid = 0;
            }
        }
    }
    if (valid && count == 3) return 0;
    for (int i = 0; i < count; ++i) close(fds[i]);
    errno = EPROTO;
    return -1;
}
