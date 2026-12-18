#!/bin/zsh
# ./run-cram.sh NAME : the threaded-CRAM repros with the programs build.sh made for NAME (count, regions).
# inputs-cram.sh makes data/good.cram and the cut-*.cram; data/*.cram.crai is reused for the region queries.
set -u
cd ${0:A:h}; b=bin d=${2:-data} n=$1
t() { perl -e 'alarm shift; exec @ARGV' "$@"; }
print "== $n: cut CRAMs read whole (serial vs threaded). cut-hdr/boundary/slice/comp = cut in a container header /"
print "   at a container boundary / inside a slice / inside a compression header; serial gives 199000 before the cut"
print "   (except cut-slice4 and cut-comp4: 3000)"
for f in good cut-hdr cut-boundary cut-slice cut-slice4 cut-comp cut-comp4; do
  for th in 0 1 4; do print "  $f -@$th: $($b/count-$n $d/$f.cram $th 2>&1 | tr '\n' ' ')"; done
done
