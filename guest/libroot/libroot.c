// SPDX-License-Identifier: GPL-3.0-or-later

// Rootless libroot for Carryseed. Tweaks dlopen @rpath/libroot.dylib and ask it where the
// bootstrap lives. Dopamine's copy asks jailbreakd; Carryseed has none, and /var/jb is a real
// directory rather than that symlink. Without this library the static fallback in some tweaks
// (the one that looks for /var/LIY) leaves paths unprefixed, so NSBundle never sees
// /var/jb/Library/...

#include <limits.h>
#include <stdlib.h>
#include <string.h>

static const char kPrefix[] = "/var/jb";

static int has_prefix(const char *path, const char *prefix) {
  size_t n = strlen(prefix);
  if (strncmp(path, prefix, n) != 0) return 0;
  return path[n] == '\0' || path[n] == '/';
}

__attribute__((visibility("default"))) const char *libroot_get_root_prefix(void) { return ""; }

__attribute__((visibility("default"))) const char *libroot_get_jbroot_prefix(void) { return kPrefix; }

__attribute__((visibility("default"))) const char *libroot_get_boot_uuid(void) {
  return "00000000-0000-0000-0000-000000000000";
}

static char *buf_for(char *resolved, int *owned) {
  if (resolved) return resolved;
  resolved = malloc(PATH_MAX);
  if (resolved) *owned = 1;
  return resolved;
}

static char *copy_out(char *resolved, int owned, const char *s) {
  if (!resolved) return NULL;
  if (strlcpy(resolved, s, PATH_MAX) >= PATH_MAX) {
    if (owned) free(resolved);
    return NULL;
  }
  return resolved;
}

// Absolute paths outside the bootstrap and outside the real mobile home gain /var/jb.
// /var/mobile is the user's data, not the bootstrap's var/mobile directory.
__attribute__((visibility("default"))) char *libroot_jbrootpath(const char *path, char *resolvedPath) {
  if (!path) return NULL;
  int owned = 0;
  resolvedPath = buf_for(resolvedPath, &owned);
  if (!resolvedPath) return NULL;
  if (path[0] != '/' || has_prefix(path, "/var/jb") || has_prefix(path, "/private/var/jb") ||
      has_prefix(path, "/var/mobile") || has_prefix(path, "/private/var/mobile"))
    return copy_out(resolvedPath, owned, path);
  if (strlcpy(resolvedPath, kPrefix, PATH_MAX) >= PATH_MAX || strlcat(resolvedPath, path, PATH_MAX) >= PATH_MAX) {
    if (owned) free(resolvedPath);
    return NULL;
  }
  return resolvedPath;
}

// A bootstrap path loses its /var/jb prefix. Anything else is already a rootfs path here.
__attribute__((visibility("default"))) char *libroot_rootfspath(const char *path, char *resolvedPath) {
  if (!path) return NULL;
  int owned = 0;
  resolvedPath = buf_for(resolvedPath, &owned);
  if (!resolvedPath) return NULL;
  const char *rest = NULL;
  if (has_prefix(path, "/var/jb"))
    rest = path + (sizeof kPrefix - 1);
  else if (has_prefix(path, "/private/var/jb"))
    rest = path + (sizeof "/private/var/jb" - 1);
  if (!rest) return copy_out(resolvedPath, owned, path);
  if (rest[0] == '\0') rest = "/";
  return copy_out(resolvedPath, owned, rest);
}
