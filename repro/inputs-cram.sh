#!/bin/zsh
# Makes the CRAM inputs of the CRAM repros in DIR (default ./data) from inputs.sh's good.bam, with samtools 1.25
# (SAMTOOLS). No reference: no_ref=1. 1,000 records a slice, one slice a container: 400 containers.
set -eu
SAMTOOLS=${SAMTOOLS:-samtools}
d=${1:-data}; cd $d
$SAMTOOLS view -C --output-fmt-option no_ref=1 --output-fmt-option seqs_per_slice=1000 -o good.cram good.bam
$SAMTOOLS index good.cram
# The container offsets (column 4 of the .crai), the slice's offset in its container (5) and size (6).
gzip -dc good.cram.crai | awk '{print $4, $5, $6}' > good.cram.containers
c() { sed -n "$1p" good.cram.containers | cut -d' ' -f$2; }
n=$(wc -l < good.cram.containers | tr -d ' ')
# Cut inside the header of container 200 (htslib#2238): 6 bytes into it.
head -c $(( $(c 200 1) + 6 )) good.cram > cut-hdr.cram
# Cut at the start of container 200 (no EOF container: hts_close should warn).
head -c $(c 200 1) good.cram > cut-boundary.cram
# Cut in the middle of the slice of container 200.
head -c $(( $(c 200 1) + $(c 200 2) + $(c 200 3) / 2 )) good.cram > cut-slice.cram
# The slice cut at container 4, within the first read-ahead.
head -c $(( $(c 4 1) + $(c 4 2) + $(c 4 3) / 2 )) good.cram > cut-slice4.cram
# Cut in the middle of the compression header of container 200, and of container 4 (the slice starts at column 5,
# after the compression header; the container header before it is 24-26 bytes here).
head -c $(( $(c 200 1) + $(c 200 2) / 2 )) good.cram > cut-comp.cram
head -c $(( $(c 4 1) + $(c 4 2) / 2 )) good.cram > cut-comp4.cram
print "containers: $n; container 200 at $(c 200 1)"
ls -l good.cram cut-*.cram
