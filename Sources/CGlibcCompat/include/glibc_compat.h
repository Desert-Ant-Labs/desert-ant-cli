// The symbols for the Ant Kernels libraries need no declaration, see glibc_compat.c.
#pragma once
#if defined(__linux__) && !defined(__ANDROID__)
#include <spawn.h>

// posix_spawn_file_actions_addchdir_np, which Swift's Glibc module hides on Ubuntu 22.04.
int desertant_spawn_chdir(posix_spawn_file_actions_t *actions, const char *path);
#endif
