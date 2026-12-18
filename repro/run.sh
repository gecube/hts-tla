#!/bin/zsh
# ./run.sh NAME [DATA]   runs every repro with the programs build.sh made for NAME, on DATA (default ./data).
set -u
cd ${0:A:h}; b=bin d=${2:-data} n=$1
t() { perl -e 'alarm shift; exec @ARGV' "$@"; }      # rc 142: killed after the timeout (a hang)
tally() { sort | uniq -c | sed 's/^ *//' | tr '\n' ';'; }

print "== $n: bgzf_seek after the reader thread met the cut (two regions of cut.bam, -@ 2), 20 runs, rc 142 = hang, 134 = abort()"
for regs in "c1:1-10 c1:6000-6010" "c1:1-10 c1:500000-500010"; do
  print "  $regs: $(for i in {1..20}; do t 5 $b/regions-$n $d/cut.bam 2 ${=regs} >/dev/null 2>&1; print "rc $?"; done | tally)"
done
print "  the same, the index loaded before the threads (IDX_FIRST=1), c1:1-10 c1:6000-6010: $(for i in {1..20}; do IDX_FIRST=1 t 5 $b/regions-$n $d/cut.bam 2 c1:1-10 c1:6000-6010 >/dev/null 2>&1; print "rc $?"; done | tally)"
print "== $n: htslib#2234, cut inside the first block (-@ 2): $(t 5 $b/count-$n $d/trunc200.bam 2 2>&1 | tail -1; print " rc $pipestatus[1]")"
print "== $n: BGZF that goes on as plain gzip (mixed.bam; 400,000 records)"
for th in 0 2 4; do print "  -@ $th: $($b/count-$n $d/mixed.bam $th 2>/dev/null)"; done
if [[ $(uname) = Darwin ]]; then
  print "== $n: one malloc(64) off the main thread fails (FAIL_AT), good.bam, -@ 2 (400,000 records)"
  for at in 5 20 100; do print "  FAIL_AT=$at: $(DYLD_INSERT_LIBRARIES=$b/failmalloc.dylib FAIL_AT=$at $b/count-$n $d/good.bam 2 2>&1 | tr '\n' ' ')"; done
fi
print "== $n: a bad SAM line after record 150,000 (without threads: 150,001), 5 runs each; slow = the reader pauses 2 ms every 1,000 records"
for th in 1 2 4; do for slow in 0 2000; do
  print "  -@ $th slow=$slow: $(for i in {1..5}; do $b/count-$n $d/bad.sam $th $slow 2>/dev/null | cut -d, -f1,3; done | tally)"
done; done
print "== $n: CPU while a SAM file stays open after EOF (small.sam)"
for th in 1 4; do print "  -@ $th: $($b/spin-$n $d/small.sam $th)"; done
