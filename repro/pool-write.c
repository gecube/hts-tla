// Copy a BAM to OUT as samtools view -@ N -b does: one thread pool for the input and the output
// (HTS_OPT_THREAD_POOL), the header read before the pool is attached. Prints sam_write1 failures,
// hts_close's results and the process's thread count after the closes and after hts_tpool_destroy;
// with WAIT=S it then stays alive S seconds (a thread left waiting on the pool wakes every 10 s).
// Usage: pool-write IN OUT NTHREADS
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <mach/mach.h>
#include <htslib/sam.h>
#include <htslib/thread_pool.h>
static int nthreads(void) {
    usleep(200000);   // a thread that has just ended can still be listed for a moment
    thread_act_array_t t; mach_msg_type_number_t n = 0;
    if (task_threads(mach_task_self(), &t, &n) != KERN_SUCCESS) return -1;
    for (mach_msg_type_number_t i = 0; i < n; i++) mach_port_deallocate(mach_task_self(), t[i]);
    vm_deallocate(mach_task_self(), (vm_address_t)t, n * sizeof(*t));
    return (int)n;
}
int main(int argc, char **argv) {
    int base = nthreads();
    htsFile *in = hts_open(argv[1], "r"), *out = hts_open(argv[2], "wb");
    if (!in || !out) return 2;
    sam_hdr_t *h = sam_hdr_read(in);
    if (!h) return 2;
    htsThreadPool p = { hts_tpool_init(atoi(argv[3])), 0 };
    if (!p.pool) return 2;
    int withpool = nthreads();
    hts_set_opt(in, HTS_OPT_THREAD_POOL, &p);
    hts_set_opt(out, HTS_OPT_THREAD_POOL, &p);
    if (sam_hdr_write(out, h) < 0) printf("sam_hdr_write failed\n");
    bam1_t *b = bam_init1(); long n = 0, wfail = 0;
    while (sam_read1(in, h, b) >= 0) {
        n++;
        if (sam_write1(out, h, b) < 0) { wfail++; break; }
    }
    int co = hts_close(out), ci = hts_close(in);
    printf("%ld records read, sam_write1 failed %ld, hts_close(out) %d, hts_close(in) %d; threads: at start %d, with the pool %d, after the closes %d",
           n, wfail, co, ci, base, withpool, nthreads());
    hts_tpool_destroy(p.pool);
    printf(", after hts_tpool_destroy %d\n", nthreads());
    fflush(stdout);
    int wait = getenv("WAIT") ? atoi(getenv("WAIT")) : 0;
    if (wait) { sleep(wait); printf("still alive after %d s\n", wait); }
    bam_destroy1(b); sam_hdr_destroy(h);
    return 0;
}
