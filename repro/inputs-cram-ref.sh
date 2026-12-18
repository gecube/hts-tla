#!/bin/zsh
# htslib#2244's inputs in DIR (default ./data/cramref): five contigs of random bases, part.fa without chrX, reads
# every 4 bp, @SQ lines with M5 and no UR (samtools dict). Use with REF_PATH/REF_CACHE set to an empty folder.
set -eu
SAMTOOLS=${SAMTOOLS:-samtools}
d=${1:-data/cramref}; mkdir -p $d/noref; cd $d
awk 'BEGIN { srand(1); split("chr1 300000 chr2 120000 chrX 80000 chrY 40000 chrM 16569", c, " ")
  for (k = 1; k <= 9; k += 2) { printf ">%s\n", c[k]; s = ""
    for (i = 0; i < c[k+1]; i++) { s = s substr("ACGT", int(rand() * 4) + 1, 1); if (length(s) == 60) { print s; s = "" } }
    if (s != "") print s } }' > ref.fa
awk '/^>/ { keep = ($1 != ">chrX") } keep' ref.fa > part.fa
{ $SAMTOOLS dict ref.fa | grep '^@SQ' | cut -f1-4
  awk '/^>/ { if (name != "") seqs[name] = s; name = substr($1, 2); order[++n] = name; s = ""; next } { s = s $0 }
    END { seqs[name] = s
      for (k = 1; k <= n; k++) { c = order[k]; L = length(seqs[c])
        for (p = 1; p + 100 <= L; p += 4) printf "r%s_%d\t0\t%s\t%d\t60\t100M\t*\t0\t0\t%s\t*\n", c, p, c, p, substr(seqs[c], p, 100) } }' ref.fa
} | $SAMTOOLS view -b -o in.bam -
$SAMTOOLS faidx part.fa
ls -l
