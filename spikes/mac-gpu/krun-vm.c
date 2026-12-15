// SPDX-License-Identifier: GPL-3.0-or-later
// The Carryseed VM on libkrun, with the Mac's GPU (docs/mac-gpu.md): libkrun in place of QEMU.
//
//   krun-vm KRUN.dylib GPU-HOST IMAGE ROOTFS DATA SOCKETS-DIR CPUS RAM-MIB [CONSOLE]
//
// The guest's RAM is one anonymous shared memory object (shm_open, never on disk), which
// libkrun maps as the RAM (krun_set_ram_fd, a patch of ours) and gpu-host maps too
// (--guest-ram /dev/fd/N): the guest's 1 GiB huge pages, the GPU region and the surface RAM, lie
// in it wherever the guest's kernel puts them. ikernel reaches gpu-host through vsock port 5555,
// which libkrun joins to SOCKETS-DIR/gpu.sock; the service's ports (27042 panel ... 27046 camera)
// and 27044 (shutdown) are SOCKETS-DIR/PORT.sock, which the Mac side connects to, as to the
// Virtualization.framework VM's vsock. With CARRYSEED_GVPROXY=PATH, gvproxy (gvisor-tap-vsock,
// podman's network on macOS) gives the guest a NAT network: virtio-net over SOCKETS-DIR/net.sock. The VM's console goes to CONSOLE (SOCKETS-DIR/console.log).
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>
#include <sys/event.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

extern char** environ;

#define RAM_BASE "0x80000000"  // libkrun's aarch64 RAM, without firmware
static const uint32_t ports[] = {27042, 27043, 27044, 27045, 27046, 8080};
// CARRYSEED_DEBUG_SHELL=1 (development): a root shell in the VM's Linux on SOCKETS-DIR/27047.sock.
static const uint32_t debug_shell_port = 27047;

// The VM lasts no longer than the process that started it (Carryseed.app): when that ends, by
// a crash, a kill or a Force Quit, the guest is asked to shut down (port 27044, as the app asks)
// and the VM ends at its power-off, or after 15 seconds regardless. A VM left behind would keep
// DATA open, and the app started again would start a second VM on it: two Linux kernels on one
// ext4, which ruined a data disk.
static const char* sockets_dir;
static pid_t starter;
static void* watch_starter(void* unused) {
  int kq = kqueue();
  struct kevent change;
  EV_SET(&change, starter, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, NULL);
  // A starter gone before the watch is set up (or never there) counts as gone.
  if (kq >= 0 && kevent(kq, &change, 1, NULL, 0, NULL) == 0 && getppid() == starter) {
    struct kevent event;
    while (kevent(kq, NULL, 0, &event, 1, NULL) < 0 && errno == EINTR) {
    }
  }
  fprintf(stderr, "krun-vm: the app that started the VM has ended; shutting the guest down\n");
  struct sockaddr_un addr = {.sun_family = AF_UNIX};
  snprintf(addr.sun_path, sizeof addr.sun_path, "%s/27044.sock", sockets_dir);
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd >= 0) {
    connect(fd, (struct sockaddr*)&addr, sizeof addr);
    close(fd);
  }
  sleep(15);
  fprintf(stderr, "krun-vm: the guest did not power off in 15 seconds; ending the VM\n");
  _exit(1);
}

static void* krun;
static void* sym(const char* name) {
  void* f = dlsym(krun, name);
  if (!f) {
    fprintf(stderr, "krun-vm: %s: %s\n", name, dlerror());
    exit(1);
  }
  return f;
}
#define CALL(name, ...)                                                          \
  do {                                                                           \
    int32_t r = ((int32_t(*)())sym(#name))(__VA_ARGS__);                         \
    if (r < 0) {                                                                 \
      fprintf(stderr, "krun-vm: " #name ": %s\n", strerror(-r));                \
      exit(1);                                                                   \
    }                                                                            \
  } while (0)

int main(int argc, char** argv) {
  if (argc != 9 && argc != 10) {
    fprintf(stderr, "usage: krun-vm KRUN.dylib GPU-HOST IMAGE ROOTFS DATA SOCKETS-DIR CPUS RAM-MIB [CONSOLE]\n");
    return 2;
  }
  const char *lib = argv[1], *gpu_host = argv[2], *image = argv[3], *rootfs = argv[4],
             *data = argv[5], *dir = argv[6];
  const int cpus = atoi(argv[7]);
  const uint64_t ram_mib = strtoull(argv[8], NULL, 10);
  if (cpus < 1 || cpus > 64 || ram_mib < 4096 || ram_mib % 1024) {
    fprintf(stderr, "krun-vm: CPUS 1-64, RAM-MIB whole GiB from 4096\n");
    return 2;
  }
  sockets_dir = dir;
  starter = getppid();

  // One VM a data disk: DATA is locked for as long as this process lives (gpu-host and gvproxy
  // do not inherit the lock; the watcher below lets it go).
  int lock = open(data, O_RDONLY | O_CLOEXEC);
  if (lock < 0) {
    perror("krun-vm: DATA");
    return 1;
  }
  if (flock(lock, LOCK_EX | LOCK_NB) != 0) {
    fprintf(stderr, "krun-vm: %s is in use by another VM\n", data);
    return 1;
  }

  // The RAM: named only for the moment it takes to open it.
  char name[64];
  snprintf(name, sizeof name, "/carryseed-ram.%d", getpid());
  int ram = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
  if (ram < 0) {
    perror("krun-vm: shm_open");
    return 1;
  }
  shm_unlink(name);
  if (ftruncate(ram, (off_t)(ram_mib << 20)) != 0) {
    perror("krun-vm: ftruncate");
    return 1;
  }

  // gpu-host, over the same memory, before the guest can ask for it: it inherits the object.
  fcntl(ram, F_SETFD, 0);
  char sock[1024], ram_path[32];
  snprintf(sock, sizeof sock, "%s/gpu.sock", dir);
  snprintf(ram_path, sizeof ram_path, "/dev/fd/%d", ram);
  unlink(sock);
  // With CARRYSEED_DISPLAY=SOCKET gpu-host draws the screen into a layer of its own, which the
  // app shows in its window (gpu/host/display_out_mac.mm); CARRYSEED_MODE=WxH is its size.
  const char* display = getenv("CARRYSEED_DISPLAY");
  const char* mode = getenv("CARRYSEED_MODE");
  char* host_argv[] = {(char*)gpu_host, "--unix", sock, "--guest-ram", ram_path,
                       "--guest-ram-base", RAM_BASE, NULL, NULL, NULL, NULL, NULL};
  if (display && *display) {
    host_argv[7] = "--display";
    host_argv[8] = (char*)display;
    host_argv[9] = "--mode";
    host_argv[10] = (char*)(mode && *mode ? mode : "1170x2532");
  }
  pid_t host;
  if ((errno = posix_spawn(&host, gpu_host, NULL, NULL, host_argv, environ)) != 0) {
    perror("krun-vm: gpu-host");
    return 1;
  }
  struct stat st;
  for (int i = 0; i < 100 && stat(sock, &st) != 0; i++) usleep(100000);
  if (stat(sock, &st) != 0) {
    fprintf(stderr, "krun-vm: gpu-host did not listen on %s\n", sock);
    kill(host, SIGTERM);
    return 1;
  }

  // The network, before the VM: gvproxy's DHCP gives eth0 192.168.127.2, its DNS the Mac's.
  pid_t net = 0;
  char net_sock[1024];
  snprintf(net_sock, sizeof net_sock, "%s/net.sock", dir);
  const char* gvproxy = getenv("CARRYSEED_GVPROXY");
  if (gvproxy && *gvproxy) {
    char listen[1100];
    snprintf(listen, sizeof listen, "unixgram://%s", net_sock);
    unlink(net_sock);
    char* net_argv[] = {(char*)gvproxy, "-listen-vfkit", listen, "-ssh-port", "-1", NULL};
    if ((errno = posix_spawn(&net, gvproxy, NULL, NULL, net_argv, environ)) != 0) {
      perror("krun-vm: gvproxy");
      kill(host, SIGTERM);
      return 1;
    }
    for (int i = 0; i < 100 && stat(net_sock, &st) != 0; i++) usleep(100000);
    if (stat(net_sock, &st) != 0) {
      fprintf(stderr, "krun-vm: gvproxy did not listen on %s\n", net_sock);
      kill(net, SIGTERM);
      kill(host, SIGTERM);
      return 1;
    }
  }

  // krun_start_enter() exits this process when the guest powers off: a watcher ends gpu-host
  // then, as it does if this process dies any other way.
  int alive[2];
  if (pipe(alive) != 0) return 1;
  pid_t watcher = fork();
  if (watcher == 0) {
    close(alive[1]);
    close(lock);
    char byte;
    while (read(alive[0], &byte, 1) != 0 && errno == EINTR) {
    }
    if (net) kill(net, SIGTERM);
    kill(host, SIGTERM);
    for (int i = 0; i < 30 && waitpid(host, NULL, WNOHANG) == 0; i++) usleep(100000);
    kill(host, SIGKILL);
    if (net) kill(net, SIGKILL);
    _exit(0);
  }
  close(alive[0]);
  fcntl(alive[1], F_SETFD, FD_CLOEXEC);
  pthread_t thread;
  if (pthread_create(&thread, NULL, watch_starter, NULL) != 0) return 1;

  // libkrun writes to the Mac side's sockets, which hang up at will: a write to one that has
  // must fail, not end the VM (SIGPIPE's default).
  signal(SIGPIPE, SIG_IGN);
  // libkrun binds its end of the network's socket in TMPDIR (krun-net-PID-N.sock): keep it in
  // SOCKETS-DIR, whose path is short, below sockaddr_un's 104 bytes whatever the caller's TMPDIR.
  setenv("TMPDIR", dir, 1);
  krun = dlopen(lib, RTLD_NOW);
  if (!krun) {
    fprintf(stderr, "krun-vm: %s\n", dlerror());
    return 1;
  }
  ((int32_t (*)(uint32_t))sym("krun_set_log_level"))(getenv("KRUN_LOG") ? atoi(getenv("KRUN_LOG")) : 2);  // warnings, to stderr
  int32_t ctx = ((int32_t (*)(void))sym("krun_create_ctx"))();
  if (ctx < 0) return 1;
  CALL(krun_set_vm_config, ctx, (uint8_t)cpus, (uint32_t)ram_mib);
  CALL(krun_set_ram_fd, ctx, ram);
  // Two 1 GiB huge pages: the GPU region and the surface RAM.
  // CARRYSEED_KERNEL_ARGS (development): more ikernel arguments, separated by commas
  // ("--log,missing"), which vm/init hands to ikernel as carryseed.args=.
  char cmdline[1024];
  const char* extra = getenv("CARRYSEED_KERNEL_ARGS");
  // CARRYSEED_PACKAGES: "sileo" or "sileo,tweaks", the Settings switches for the rootless
  // packages (docker/entrypoint.sh), as carryseed.packages=.
  const char* packages = getenv("CARRYSEED_PACKAGES");
  if (packages && strspn(packages, "abcdefghijklmnopqrstuvwxyz,") != strlen(packages)) packages = NULL;
  const char* shell_env = getenv("CARRYSEED_DEBUG_SHELL");
  const bool debug_shell = shell_env && !strcmp(shell_env, "1");
  int cl = snprintf(cmdline, sizeof cmdline,
                    "console=hvc0 root=/dev/vda ro rootfstype=ext4 init=/sbin/carryseed-init quiet "
                    "hugepagesz=1G hugepages=2 carryseed.gpu=vsock:2:5555%s%s%s%s%s",
                    extra && *extra ? " carryseed.args=" : "", extra && *extra ? extra : "",
                    packages && *packages ? " carryseed.packages=" : "", packages && *packages ? packages : "",
                    debug_shell ? " carryseed.shell=1" : "");
  if (cl < 0 || (size_t)cl >= sizeof cmdline || (extra && strpbrk(extra, " \t\n"))) {
    fprintf(stderr, "krun-vm: CARRYSEED_KERNEL_ARGS must be short and have no spaces (commas between)\n");
    return 1;
  }
  CALL(krun_set_kernel, ctx, image, 0 /* KRUN_KERNEL_FORMAT_RAW */, NULL, cmdline);
  CALL(krun_disable_implicit_init, ctx);
  CALL(krun_add_disk2, ctx, "root", rootfs, 0 /* KRUN_DISK_FORMAT_RAW */, true);
  CALL(krun_add_disk2, ctx, "data", data, 0, false);
  if (net) {
    uint8_t mac[6] = {0x5a, 0x94, 0xef, 0xe4, 0x0c, 0xee};
    const uint32_t features = 1u << 0 | 1u << 1 | 1u << 7 | 1u << 10 | 1u << 11 | 1u << 14;  // COMPAT_NET_FEATURES
    CALL(krun_add_net_unixgram, ctx, net_sock, -1, mac, features, 1u /* NET_FLAG_VFKIT */);
  }
  CALL(krun_disable_implicit_vsock, ctx);
  CALL(krun_add_vsock, ctx, 0u);  // no TSI: the guest's kernel is our own
  CALL(krun_add_vsock_port2, ctx, 5555u, sock, false);
  for (size_t i = 0; i < sizeof ports / sizeof *ports; i++) {
    char path[1024];
    snprintf(path, sizeof path, "%s/%u.sock", dir, ports[i]);
    unlink(path);
    CALL(krun_add_vsock_port2, ctx, ports[i], path, true);
  }
  if (debug_shell) {
    char path[1024];
    snprintf(path, sizeof path, "%s/%u.sock", dir, debug_shell_port);
    unlink(path);
    CALL(krun_add_vsock_port2, ctx, debug_shell_port, path, true);
  }
  char console[1024];
  snprintf(console, sizeof console, "%s", argc == 10 ? argv[9] : "");
  if (argc != 10) snprintf(console, sizeof console, "%s/console.log", dir);
  CALL(krun_set_console_output, ctx, console);
  CALL(krun_start_enter, ctx);
  return 1;
}
