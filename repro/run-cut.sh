#!/bin/zsh
# ./run-cut.sh NAME... : the bgzf_seek repro on builds with patches/widen-bgzf-cut.diff (the reader thread sleeps
# 300 ms when it meets the cut block, so the second seek is waiting when it fails). build.sh NAMEcut first.
set -u
cd ${0:A:h}; b=bin d=${DATA:-data}
t() { perl -e 'alarm shift; exec @ARGV' "$@"; }      # rc 142: killed after the timeout (a hang); 134: abort()
for n in "$@"; do
  print "== ${n}cut: two regions of cut.bam, the second past the cut, -@ 2, 10 runs"
  print "  $(for i in {1..10}; do t 5 $b/regions-${n}cut $d/cut.bam 2 c1:1-10 c1:500000-500010 >/dev/null 2>&1; print "rc $?"; done | sort | uniq -c | sed 's/^ *//' | tr '\n' ';')"
done
