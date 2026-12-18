// Read a SAM file to EOF with threads, then keep it open for 2 s and report the CPU time used meanwhile.
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <sys/resource.h>
#include <htslib/sam.h>
static double cpu(void) { struct rusage u; getrusage(RUSAGE_SELF, &u);
    return u.ru_utime.tv_sec + u.ru_utime.tv_usec / 1e6 + u.ru_stime.tv_sec + u.ru_stime.tv_usec / 1e6; }
int main(int argc, char **argv) {
    htsFile *fp = hts_open(argv[1], "r");
    if (!fp || hts_set_threads(fp, atoi(argv[2])) < 0) return 2;
    sam_hdr_t *h = sam_hdr_read(fp); bam1_t *b = bam_init1(); long n = 0;
    while (sam_read1(fp, h, b) >= 0) n++;
    double c0 = cpu(); sleep(2); double c1 = cpu();
    printf("%ld records; CPU while open after EOF: %.2f s in 2 s\n", n, c1 - c0);
    hts_close(fp); return 0;
}
