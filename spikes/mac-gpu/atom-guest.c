// SPDX-License-Identifier: GPL-3.0-or-later
// Guest side: a 1 GiB huge page, its physical address, then N atomic increments on word 0.
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>
int main(int argc, char **argv) {
  size_t size = 1ul << 30;
  uint64_t *p = mmap(NULL, size, PROT_READ | PROT_WRITE,
                     MAP_SHARED | MAP_ANONYMOUS | MAP_HUGETLB | (30 << MAP_HUGE_SHIFT), -1, 0);
  if (p == MAP_FAILED) { perror("mmap"); return 1; }
  p[0] = 0; p[1] = 0;
  int fd = open("/proc/self/pagemap", O_RDONLY);
  uint64_t e; pread(fd, &e, 8, ((uintptr_t)p / 4096) * 8);
  uint64_t phys = (e & ((1ull << 55) - 1)) * 4096;
  printf("phys 0x%llx\n", (unsigned long long)phys); fflush(stdout);
  FILE *f = fopen("/mnt/phys", "w"); fprintf(f, "%llu\n", (unsigned long long)phys); fclose(f);
  while (__atomic_load_n(&p[1], __ATOMIC_ACQUIRE) != 1) ;   // the Mac says go
  long n = atol(argv[1]);
  for (long i = 0; i < n; i++) __atomic_fetch_add(&p[0], 1, __ATOMIC_SEQ_CST);
  __atomic_store_n(&p[2], 1, __ATOMIC_RELEASE);
  while (__atomic_load_n(&p[3], __ATOMIC_ACQUIRE) != 1) ;   // the Mac is done
  printf("final %llu\n", (unsigned long long)__atomic_load_n(&p[0], __ATOMIC_SEQ_CST));
  return 0;
}
