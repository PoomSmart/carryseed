// SPDX-License-Identifier: GPL-3.0-or-later
// Mac side: maps the guest's RAM file at the huge page, N atomic increments on word 0.
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>
int main(int argc, char **argv) {
  uint64_t off = strtoull(argv[2], 0, 0) - 0x40000000ull;
  int fd = open(argv[1], O_RDWR);
  uint64_t *p = mmap(NULL, 1 << 30, PROT_READ | PROT_WRITE, MAP_SHARED, fd, off);
  if (p == MAP_FAILED) { perror("mmap"); return 1; }
  long n = atol(argv[3]);
  __atomic_store_n(&p[1], 1, __ATOMIC_RELEASE);
  for (long i = 0; i < n; i++) __atomic_fetch_add(&p[0], 1, __ATOMIC_SEQ_CST);
  while (__atomic_load_n(&p[2], __ATOMIC_ACQUIRE) != 1) ;
  printf("host final %llu (expect %ld)\n", (unsigned long long)__atomic_load_n(&p[0], __ATOMIC_SEQ_CST), 2 * n);
  __atomic_store_n(&p[3], 1, __ATOMIC_RELEASE);
  return 0;
}
