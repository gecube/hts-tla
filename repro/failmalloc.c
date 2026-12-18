// DYLD_INSERT_LIBRARIES shim: the FAIL_AT-th malloc(64) made off the main thread returns NULL.
// In a process that only reads one BGZF file with threads, those are the thread pool's job
// structs (sizeof(hts_tpool_job) == 64), allocated by hts_tpool_dispatch3 in bgzf_mt_reader.
#include <stdlib.h>
#include <stdio.h>
#include <pthread.h>
#include <stdatomic.h>
static _Atomic long n64;
static void *fm_malloc(size_t n) {
    if (n == 64 && !pthread_main_np()) {
        long c = atomic_fetch_add(&n64, 1) + 1;
        static long at = -1;
        if (at < 0) { const char *s = getenv("FAIL_AT"); at = s ? atol(s) : 0; }
        if (c == at) return NULL;
    }
    return malloc(n);
}
__attribute__((used)) static const struct { const void *replacement, *replacee; } interposers[]
    __attribute__((section("__DATA,__interpose"))) = { { (const void *)fm_malloc, (const void *)malloc } };
