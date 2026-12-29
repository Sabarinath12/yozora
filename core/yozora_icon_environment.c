#define _POSIX_C_SOURCE 200809L
#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#endif
#include "yozora_icon_environment.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* a root-owned plist is read and replaced by rename, never opened for writing */
int yozora_icon_bundle_writable(const char *plist)
{
    char probe[PATH_MAX];
    if (!plist || !*plist || access(plist, R_OK) != 0)
        return 0;
    int length = snprintf(probe, sizeof(probe), "%s.XXXXXX", plist);
    if (length < 0 || (size_t)length >= sizeof(probe))
        return 0;
    int fd = mkstemp(probe);
    if (fd < 0)
        return 0;
    int closed = close(fd);
    return unlink(probe) == 0 && closed == 0;
}

int yozora_icon_cache_environment(char *const *source, char **out, size_t capacity)
{
    size_t count = 0;
    if (!source || !out || capacity < 3)
        return 0;
    for (; *source; ++source) {
        if (!strncmp(*source, "HOME=", 5) || !strncmp(*source, "CFFIXED_USER_HOME=", 18))
            continue;
        if (count >= capacity - 3)
            return 0;
        out[count++] = *source;
    }
    out[count++] = "HOME=/var/mobile";
    out[count++] = "CFFIXED_USER_HOME=/var/mobile";
    out[count] = NULL;
    return 1;
}
