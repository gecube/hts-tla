// Read an alignment file with N decoding threads; print how many records came back, sam_read1's last
// return value and errno at that point. Usage: count FILE NTHREADS [SLOW_US]
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <htslib/sam.h>
int main(int argc, char **argv) {
    htsFile *fp = hts_open(argv[1], "r");
    if (!fp) return 2;
    int n = atoi(argv[2]);
    if (n > 0 && hts_set_threads(fp, n) < 0) return 2;
    sam_hdr_t *h = sam_hdr_read(fp);
    if (!h) return 2;
    bam1_t *b = bam_init1();
    long cnt = 0; int r; int slow = argc > 3 ? atoi(argv[3]) : 0;
    errno = 0;
    while ((r = sam_read1(fp, h, b)) >= 0) {
        cnt++;
        if (slow && cnt % 1000 == 0) usleep(slow);   // a consumer that falls behind
        errno = 0;
    }
    int e = errno;
    int c = hts_close(fp);
    printf("%ld records, sam_read1 %d, errno %d (%s), close %d\n", cnt, r, e, e ? strerror(e) : "-", c);
    return 0;
}
