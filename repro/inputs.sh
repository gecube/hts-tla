#!/bin/zsh
# Makes the inputs of every repro in DIR (default ./data) with samtools and bgzip 1.25 (SAMTOOLS, BGZIP).
set -eu
SAMTOOLS=${SAMTOOLS:-samtools} BGZIP=${BGZIP:-bgzip}
d=${1:-data}; mkdir -p $d; cd $d
# 400,000 single-end 50 bp records on one contig, coordinate-sorted.
awk 'BEGIN { printf "@HD\tVN:1.6\tSO:coordinate\n@SQ\tSN:c1\tLN:2000000\n"; srand(7);
  for (i = 0; i < 400000; i++) { s = ""; q = ""; for (j = 0; j < 50; j++) { s = s substr("ACGT", int(rand() * 4) + 1, 1); q = q "I" }
    printf "r%d\t0\tc1\t%d\t60\t50M\t*\t0\t0\t%s\t%s\n", i, int(i * 4.5) + 1, s, q } }' > good.sam
$SAMTOOLS view -b --no-PG -o good.bam good.sam
$SAMTOOLS index good.bam
# cut.bam: good.bam cut inside its fifth BGZF block (byte 39,943), with good.bam's index.
head -c 39943 good.bam > cut.bam; cp good.bam.bai cut.bam.bai
# trunc200.bam: cut inside the first block (htslib#2234).
head -c 200 good.bam > trunc200.bam
# mixed.bam: the first half of the uncompressed BAM as BGZF (without the EOF block), the rest as one plain gzip member.
gzip -dc good.bam > raw.bin; n=$(wc -c < raw.bin); half=$((n / 2))
head -c $half raw.bin | $BGZIP -c > p1.gz; s=$(wc -c < p1.gz); head -c $((s - 28)) p1.gz > mixed.bam
tail -c +$((half + 1)) raw.bin | gzip -c >> mixed.bam; rm -f raw.bin p1.gz
# bad.sam: an empty line after record 150,000 of 200,000 (htslib#2241's file).
awk 'BEGIN { printf "@SQ\tSN:c1\tLN:100000\n"
  for (i = 0; i < 200000; i++) {
    printf "r%d\t0\tc1\t%d\t60\t10M\t*\t0\t0\tACGTACGTAC\tIIIIIIIIII\n", i, i % 99000 + 1
    if (i == 150000) print ""
  } }' > bad.sam
head -50 good.sam > small.sam
ls -l
