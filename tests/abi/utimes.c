// SPDX-License-Identifier: GPL-3.0-or-later

// utimes and futimes: Darwin's timeval is a 64-bit tv_sec, a 32-bit tv_usec and 4 bytes of
// padding. Whatever is in the padding does not count (dpkg passes timevals with garbage
// there), and microseconds out of range are carried into the seconds, not refused.
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

#include "abi.h"

static void set(struct timeval tv[2], int64_t sec, int32_t usec) {
  for (int i = 0; i < 2; ++i) {
    memset(&tv[i], 0xa5, sizeof tv[i]);  // the padding as a caller may leave it
    tv[i].tv_sec = sec;
    tv[i].tv_usec = usec;
  }
}

static void rec_times(const char* key, const char* path, int r) {
  struct stat st;
  if (r != 0) {
    REC(key, "r=%d errno=%d", r, errno);
  } else if (stat(path, &st) != 0) {
    REC(key, "stat failed");
  } else {
    REC(key, "r=0 mtime=%lld.%09ld atime=%lld.%09ld", (long long)st.st_mtimespec.tv_sec,
        st.st_mtimespec.tv_nsec, (long long)st.st_atimespec.tv_sec, st.st_atimespec.tv_nsec);
  }
}

int main(void) {
  char dir[] = "/tmp/abi-utimes-XXXXXX";
  if (!mkdtemp(dir)) return 1;
  char file[256];
  snprintf(file, sizeof file, "%s/f", dir);
  int fd = open(file, O_CREAT | O_RDWR, 0644);
  if (fd < 0) return 1;

  struct timeval tv[2];
  set(tv, 1700000000, 123456);
  rec_times("utimes.padding", file, utimes(file, tv));
  set(tv, 1700000100, 654321);
  rec_times("futimes.padding", file, futimes(fd, tv));
  set(tv, 1700000200, 2500000);
  rec_times("utimes.usec_over", file, utimes(file, tv));
  set(tv, 1700000300, -1);
  rec_times("utimes.usec_negative", file, utimes(file, tv));

  close(fd);
  unlink(file);
  rmdir(dir);
  ABI_END();
  return 0;
}
