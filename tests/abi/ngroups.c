// SPDX-License-Identifier: GPL-3.0-or-later

// How many supplementary groups a process may have. Darwin's sysconf(_SC_NGROUPS_MAX) asks
// the kernel (kern.ngroups); apt sizes an array with it before it drops to the _apt user,
// so a failed sysctl there is a crash (new gid_t[-1]). And getgroups: asked with 0 it
// counts, and given that much room it fills it.
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/sysctl.h>
#include <sys/types.h>
#include <unistd.h>

#include "abi.h"

int main(void) {
  int mib[2] = {CTL_KERN, KERN_NGROUPS};
  int v = -1;
  size_t size = sizeof v;
  int r = sysctl(mib, 2, &v, &size, NULL, 0);
  REC("sysctl.kern_ngroups", "r=%d size=%zu value=%d", r, size, v);

  v = -1;
  size = sizeof v;
  r = sysctlbyname("kern.ngroups", &v, &size, NULL, 0);
  REC("sysctlbyname.kern_ngroups", "r=%d size=%zu value=%d", r, size, v);

  errno = 0;
  long max = sysconf(_SC_NGROUPS_MAX);
  REC("sysconf.ngroups_max", "%ld errno=%d", max, errno);

  int count = getgroups(0, NULL);
  REC("getgroups.count", "%s", count >= 1 ? "at least one" : "none");
  if (count >= 1) {
    gid_t* list = calloc((size_t)count, sizeof *list);
    int again = getgroups(count, list);
    REC("getgroups.fill", "%s", again == count ? "the count" : "differs");
    free(list);
  }
  ABI_END();
}
