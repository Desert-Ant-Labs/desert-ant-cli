// In a file of its own, because _GNU_SOURCE changes what strtol means in glibc_compat.c on glibc 2.38.
#if defined(__linux__) && !defined(__ANDROID__)
#define _GNU_SOURCE
#include "glibc_compat.h"

int desertant_spawn_chdir(posix_spawn_file_actions_t *actions, const char *path) {
    return posix_spawn_file_actions_addchdir_np(actions, path);
}
#endif
