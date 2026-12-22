#include <fcntl.h>
#include <signal.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

// #define DEBUG

#ifdef DEBUG
#define debug(...)                                                             \
  do {                                                                         \
    fprintf(stderr, "%s:%d\t(fn \"%s\")  - ", __FILE__, __LINE__, __func__);   \
    fprintf(stderr, __VA_ARGS__);                                              \
    fprintf(stderr, "\n");                                                     \
  } while (0)
#else
#define debug(...)
#endif

#define error(...)                                                             \
  do {                                                                         \
    fprintf(stderr, "%s:%d\t(fn: \"%s\")  - ", __FILE__, __LINE__, __func__);  \
    fprintf(stderr, __VA_ARGS__);                                              \
    fprintf(stderr, "\n");                                                     \
  } while (0)

static const int PIPE_READ = 0;
static const int PIPE_WRITE = 1;

/* We are choosing an exit code which is not reserved see:
 * https://www.tldp.org/LDP/abs/html/exitcodes.html. */
static const int FORK_EXEC_FAILURE = 125;

/* Must match @ready in Exile.Process.Exec. */
static const char READY = 'R';

static int set_flag(int fd, int flags) {
  return fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | flags);
}

static int set_cloexec(int fd) {
  int flags = fcntl(fd, F_GETFD);
  if (flags == -1)
    return -1;
  return fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
}

static int send_io_fds(int socket, int stdin_fd, int stdout_fd, int stderr_fd) {
  struct msghdr msg = {0};
  struct cmsghdr *cmsg;
  int fds[3];
  char buf[CMSG_SPACE(3 * sizeof(int))];
  char dup[256];
  struct iovec io;

  memset(buf, '\0', sizeof(buf));

  io.iov_base = &dup;
  io.iov_len = sizeof(dup);

  msg.msg_iov = &io;
  msg.msg_iovlen = 1;
  msg.msg_control = buf;
  msg.msg_controllen = sizeof(buf);

  cmsg = CMSG_FIRSTHDR(&msg);
  cmsg->cmsg_level = SOL_SOCKET;
  cmsg->cmsg_type = SCM_RIGHTS;
  cmsg->cmsg_len = CMSG_LEN(3 * sizeof(int));

  fds[0] = stdin_fd;
  fds[1] = stdout_fd;
  fds[2] = stderr_fd;

  debug("stdout: %d, stderr: %d", stdout_fd, stderr_fd);

  memcpy((int *)CMSG_DATA(cmsg), fds, 3 * sizeof(int));

  if (sendmsg(socket, &msg, 0) < 0) {
    debug("Failed to send message");
    return EXIT_FAILURE;
  }

  return EXIT_SUCCESS;
}

static void close_pipes(int pipes[3][2]) {
  for (int i = 0; i < 3; i++) {
    if (pipes[i][PIPE_READ] > 0)
      close(pipes[i][PIPE_READ]);
    if (pipes[i][PIPE_WRITE] > 0)
      close(pipes[i][PIPE_WRITE]);
  }
}

static int exec_process(char const *bin, char *const *args, int socket,
                        char const *stderr_str) {
  int pipes[3][2] = {{0, 0}, {0, 0}, {0, 0}};
  int r_cmdin, w_cmdin, r_cmdout, w_cmdout, r_cmderr, w_cmderr;

  if (pipe(pipes[STDIN_FILENO]) == -1 || pipe(pipes[STDOUT_FILENO]) == -1 ||
      pipe(pipes[STDERR_FILENO]) == -1) {
    perror("[spawner] failed to create pipes");
    close_pipes(pipes);
    return 1;
  }

  debug("created pipes");

  r_cmdin = pipes[STDIN_FILENO][PIPE_READ];
  w_cmdin = pipes[STDIN_FILENO][PIPE_WRITE];

  r_cmdout = pipes[STDOUT_FILENO][PIPE_READ];
  w_cmdout = pipes[STDOUT_FILENO][PIPE_WRITE];

  r_cmderr = pipes[STDERR_FILENO][PIPE_READ];
  w_cmderr = pipes[STDERR_FILENO][PIPE_WRITE];

  // Set FD_CLOEXEC on all pipe fds to prevent leaking to child process
  if (set_cloexec(r_cmdin) < 0 || set_cloexec(w_cmdin) < 0 ||
      set_cloexec(r_cmdout) < 0 || set_cloexec(w_cmdout) < 0 ||
      set_cloexec(r_cmderr) < 0 || set_cloexec(w_cmderr) < 0) {
    perror("[spawner] failed to set cloexec for pipes");
    close_pipes(pipes);
    return 1;
  }

  // Set O_NONBLOCK on fds that need non-blocking I/O
  if (set_flag(w_cmdin, O_NONBLOCK) < 0 ||
      set_flag(r_cmdout, O_NONBLOCK) < 0 ||
      set_flag(r_cmderr, O_NONBLOCK) < 0) {
    perror("[spawner] failed to set flags for pipes");
    close_pipes(pipes);
    return 1;
  }

  debug("set fd flags to pipes");

  if (send_io_fds(socket, w_cmdin, r_cmdout, r_cmderr) != EXIT_SUCCESS) {
    perror("[spawner] failed to send fd via socket");
    close_pipes(pipes);
    return 1;
  }

  debug("sent fds over UDS");

  // stdout is the port until it is replaced below
  if (write(STDOUT_FILENO, &READY, 1) != 1) {
    perror("[spawner] failed to signal readiness");
    close_pipes(pipes);
    return 1;
  }

  close(STDIN_FILENO);
  close(w_cmdin);
  if (dup2(r_cmdin, STDIN_FILENO) < 0) {
    perror("[spawner] failed to dup to stdin");
    _exit(FORK_EXEC_FAILURE);
  }

  close(STDOUT_FILENO);
  close(r_cmdout);
  if (dup2(w_cmdout, STDOUT_FILENO) < 0) {
    perror("[spawner] failed to dup to stdout");
    _exit(FORK_EXEC_FAILURE);
  }

  if (strcmp(stderr_str, "redirect_to_stdout") == 0) {
    close(STDERR_FILENO);
    close(r_cmderr);
    close(w_cmderr);

    if (dup2(w_cmdout, STDERR_FILENO) < 0) {
      perror("[spawner] failed to redirect stderr to stdout");
      _exit(FORK_EXEC_FAILURE);
    }
  } else if (strcmp(stderr_str, "consume") == 0) {
    close(STDERR_FILENO);
    close(r_cmderr);

    if (dup2(w_cmderr, STDERR_FILENO) < 0) {
      perror("[spawner] failed to dup to stderr");
      _exit(FORK_EXEC_FAILURE);
    }
  } else if (strcmp(stderr_str, "disable") == 0) {
    close(STDERR_FILENO);
    close(r_cmderr);
    close(w_cmderr);

    int null_fd = open("/dev/null", O_WRONLY);
    if (null_fd < 0 || dup2(null_fd, STDERR_FILENO) < 0) {
      perror("[spawner] failed to dup to stderr");
      _exit(FORK_EXEC_FAILURE);
    }
    if (null_fd != STDERR_FILENO)
      close(null_fd);
  } else {
    close(r_cmderr);
    close(w_cmderr);
  }

  debug("exec %s", bin);

  execvp(bin, args);
  perror("[spawner] execvp(): failed");

  _exit(FORK_EXEC_FAILURE);
}

static int spawn(const char *socket_path, const char *stderr_str,
                 const char *bin, char *const *args) {
  int socket_fd;
  struct sockaddr_un socket_addr;

#ifdef SOCK_CLOEXEC
  socket_fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
#else
  socket_fd = socket(AF_UNIX, SOCK_STREAM, 0);
#endif

  if (socket_fd == -1) {
    debug("Failed to create socket");
    return EXIT_FAILURE;
  }

#ifndef SOCK_CLOEXEC
  if (set_cloexec(socket_fd) == -1) {
    debug("Failed to set FD_CLOEXEC on socket");
    close(socket_fd);
    return EXIT_FAILURE;
  }
#endif

  debug("created domain socket");

  memset(&socket_addr, 0, sizeof(struct sockaddr_un));
  socket_addr.sun_family = AF_UNIX;
  strncpy(socket_addr.sun_path, socket_path, sizeof(socket_addr.sun_path) - 1);

  if (connect(socket_fd, (struct sockaddr *)&socket_addr,
              sizeof(struct sockaddr_un)) == -1) {
    debug("Failed to connect to socket");
    return EXIT_FAILURE;
  }

  debug("connected to exile");

  if (exec_process(bin, args, socket_fd, stderr_str) != 0)
    return EXIT_FAILURE;

  // we should never reach here
  return EXIT_SUCCESS;
}

int main(int argc, const char *argv[]) {
  int status, i;
  const char **exec_argv;

  if (argc < 4) {
    debug("expected at least 3 arguments, passed %d", argc);
    status = EXIT_FAILURE;
  } else {
    exec_argv = malloc((argc - 3 + 1) * sizeof(char *));

    for (i = 3; i < argc; i++)
      exec_argv[i - 3] = argv[i];

    exec_argv[i - 3] = NULL;

    debug("socket path: %s stderr: %s bin: %s", argv[1], argv[2], argv[3]);
    status = spawn(argv[1], argv[2], argv[3], (char *const *)exec_argv);
  }

  exit(status);
}
