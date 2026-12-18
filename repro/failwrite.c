// DYLD_INSERT_LIBRARIES shim (macOS): write(2) to a file whose path ends in FAIL_SUFFIX fails with ENOSPC
// once it would take that file past FAIL_AFTER bytes, and every write after that too (a full disk).
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <string.h>
#include <stdlib.h>
#include <sys/param.h>
#include <sys/stat.h>
static ssize_t fw_write(int fd, const void *buf, size_t n) {
    const char *suf = getenv("FAIL_SUFFIX"), *lim = getenv("FAIL_AFTER");
    if (suf && lim) {
        char path[MAXPATHLEN];
        size_t ls = strlen(suf), lp;
        if (fcntl(fd, F_GETPATH, path) == 0 && (lp = strlen(path)) >= ls && strcmp(path + lp - ls, suf) == 0) {
            off_t pos = lseek(fd, 0, SEEK_CUR);
            if (pos >= 0 && (long long)pos + (long long)n > atoll(lim)) { errno = ENOSPC; return -1; }
        }
    }
    return write(fd, buf, n);
}
__attribute__((used)) static const struct { const void *replacement, *replacee; } interposers[]
    __attribute__((section("__DATA,__interpose"))) = { { (const void *)fw_write, (const void *)write } };
