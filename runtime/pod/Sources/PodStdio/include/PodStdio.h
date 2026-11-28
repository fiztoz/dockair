#ifndef DOCKAIR_POD_STDIO_H
#define DOCKAIR_POD_STDIO_H

// Receives stdin, stdout and stderr in one SCM_RIGHTS message.
int pod_receive_stdio(int socket_fd, int fds[3]);

#endif
