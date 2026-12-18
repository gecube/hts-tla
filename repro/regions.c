// Read regions of an indexed BAM with N decoding threads through one multi-region iterator, as
// samtools view FILE REGION... does. Usage: regions FILE NTHREADS REGION...
#include <stdio.h>
#include <stdlib.h>
#include <htslib/sam.h>
int main(int argc, char **argv) {
    htsFile *fp = hts_open(argv[1], "r");
    if (!fp) return 2;
    int n = atoi(argv[2]);
    // As samtools view does: the header, then the threads, then the index. With IDX_FIRST=1 the index is
    // loaded before the threads start, so the first seek comes at once.
    sam_hdr_t *h = sam_hdr_read(fp);
    if (!h) return 2;
    int idx_first = getenv("IDX_FIRST") && atoi(getenv("IDX_FIRST"));
    hts_idx_t *idx = idx_first ? sam_index_load(fp, argv[1]) : NULL;
    if (n > 0 && hts_set_threads(fp, n) < 0) return 2;
    if (!idx_first) idx = sam_index_load(fp, argv[1]);
    if (!idx) return 2;
    hts_itr_t *itr = sam_itr_regarray(idx, h, argv + 3, argc - 3);
    if (!itr) return 2;
    bam1_t *b = bam_init1(); long cnt = 0; int r;
    while ((r = sam_itr_next(fp, itr, b)) >= 0) cnt++;
    printf("%ld records, sam_itr_next %d\n", cnt, r); fflush(stdout);
    hts_itr_destroy(itr); hts_idx_destroy(idx); sam_hdr_destroy(h); bam_destroy1(b);
    printf("close %d\n", hts_close(fp));
    return 0;
}
