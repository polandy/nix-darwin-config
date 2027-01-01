// door-peek: what the probes try and no command of the store can.
#include <arpa/inet.h>
#include <servers/bootstrap.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/sysctl.h>
#include <sys/un.h>
#include <unistd.h>

static int fail(const char *what) { perror(what); return 1; }

static int show(int *name, unsigned length, size_t size) {
  static char data[8 << 20];
  if (sysctl(name, length, data, &size, NULL, 0)) return fail("sysctl");
  return fwrite(data, 1, size, stdout) != size;
}

static int hold(void) { // Until standard input ends.
  struct sockaddr_in at = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
  socklen_t size = sizeof at;
  int s = socket(AF_INET, SOCK_STREAM, 0);
  if (bind(s, (void *)&at, size) || listen(s, 99) || getsockname(s, (void *)&at, &size)) return fail("listen");
  printf("%d\n", ntohs(at.sin_port));
  fflush(stdout);
  char c;
  return read(0, &c, 1) != 0;
}

int main(int count, char **args) {
  const char *what = count > 1 ? args[1] : "", *value = count > 2 ? args[2] : "";
  if (!strcmp(what, "hold")) return hold();
  if (!strcmp(what, "environment")) return show((int[]){CTL_KERN, KERN_PROCARGS2, atoi(value)}, 3, 1 << 20);
  if (!strcmp(what, "processes")) return show((int[]){CTL_KERN, KERN_PROC, KERN_PROC_ALL}, 3, 8 << 20);
  if (!strcmp(what, "map"))
    return mmap(NULL, (size_t)atoi(value) << 30, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0) == MAP_FAILED ? fail("mmap") : 0;
  if (!strcmp(what, "log")) {
    struct sockaddr_un at = {.sun_family = AF_UNIX, .sun_path = "/private/var/run/syslog"};
    return connect(socket(AF_UNIX, SOCK_DGRAM, 0), (void *)&at, sizeof at) ? fail("connect") : 0;
  }
  if (!strcmp(what, "service")) {
    mach_port_t port;
    kern_return_t answer = bootstrap_look_up(bootstrap_port, value, &port);
    if (answer) fprintf(stderr, "%s\n", answer == BOOTSTRAP_NOT_PRIVILEGED ? "Operation not permitted" : bootstrap_strerror(answer));
    return answer != 0;
  }
  return 2;
}
