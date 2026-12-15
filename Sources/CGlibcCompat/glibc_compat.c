// The Ant Kernels static libraries are compiled against glibc 2.38 or later, whose
// headers turn strtol and fscanf into __isoc23_strtol and __isoc23_fscanf. glibc 2.35,
// the floor of the build image, has neither, so the link fails. These forward to the
// older names; the kernels read decimal numbers from sysfs and cgroup files, where
// the two behave the same. Remove once the kernels build against an older glibc.
#if defined(__linux__) && !defined(__ANDROID__)
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>

long __isoc23_strtol(const char *s, char **end, int base) { return strtol(s, end, base); }

int __isoc23_fscanf(FILE *file, const char *format, ...) {
    va_list args;
    va_start(args, format);
    int n = vfscanf(file, format, args);
    va_end(args);
    return n;
}
#endif
