// Write a BAM as CRAM 3.1 with N threads against a reference, as
// samtools view -@ N -O cram,version=3.1 -T REF --output-fmt-option embed_ref=1 -o OUT IN does.
// Usage: cram-write IN.bam REF.fa OUT.cram NTHREADS
#include <stdio.h>
#include <stdlib.h>
#include <htslib/sam.h>
#include <htslib/thread_pool.h>
#include <htslib/cram.h>
int main(int argc, char **argv) {
    samFile *in = sam_open(argv[1], "r");
    sam_hdr_t *h = in ? sam_hdr_read(in) : NULL;
    if (!h) return 2;
    htsFormat fmt = {0};
    if (hts_parse_format(&fmt, "cram,version=3.1") < 0) return 2;
    samFile *out = hts_open_format(argv[3], "wc", &fmt);
    if (!out) return 2;
    if (hts_set_fai_filename(out, argv[2]) < 0) return 2;
    hts_set_opt(out, CRAM_OPT_EMBED_REF, 1);
    int n = atoi(argv[4]);
    htsThreadPool p = {NULL, 0};
    if (n > 0) {   // one pool for both files, as samtools does
        p.pool = hts_tpool_init(n);
        hts_set_opt(in, HTS_OPT_THREAD_POOL, &p);
        hts_set_opt(out, HTS_OPT_THREAD_POOL, &p);
    }
    if (sam_hdr_write(out, h) < 0) return 2;
    bam1_t *b = bam_init1(); long cnt = 0; int r, w = 0;
    while ((r = sam_read1(in, h, b)) >= 0) {
        if ((w = sam_write1(out, h, b)) < 0) break;
        cnt++;
    }
    int c = hts_close(out);
    printf("%ld records written, last sam_write1 %d, hts_close %d\n", cnt, w, c);
    hts_close(in); bam_destroy1(b); sam_hdr_destroy(h);
    if (p.pool) hts_tpool_destroy(p.pool);
    return (w < 0 || c < 0) ? 1 : 0;
}
