#!/bin/zsh
# ./run-rs.sh SAMTOOLS [ORACLE] : today's htslib threading findings through a samtools CLI (samtools-rs, or any
# samtools), next to ORACLE (samtools 1.25) without threads. Inputs from ./inputs.sh in DATA (default ./data);
# makes cram/ inputs there too (no reference: no_ref=1). rc 142: killed after the timeout (a hang).
set -u
cd ${0:A:h}
S=${1:A} O=${2:-samtools} d=${DATA:-data}
t() { perl -e 'alarm shift; exec @ARGV' 10 "$@"; }
uniqn() { cut -f1 | sort -u | wc -l | tr -d ' '; }
if [[ ! -f $d/good.cram ]]; then
  $O view -C -O cram,seqs_per_slice=1000 --output-fmt-option no_ref=1 -o $d/good.cram $d/good.bam && $O index $d/good.cram
  off=$(gzip -dc $d/good.cram.crai | awk '{print $4}' | uniq | sed -n 20p)        # the 20th container
  head -c $((off + 6)) $d/good.cram > $d/cuthdr.cram; cp $d/good.cram.crai $d/cuthdr.cram.crai   # cut in its header
  head -c $((off + 4000)) $d/good.cram > $d/cutslice.cram; cp $d/good.cram.crai $d/cutslice.cram.crai   # cut in its data
fi
run() {  # LABEL CMD... : rc, stdout (first line), last stderr line
  local label=$1; shift
  local out err rc; out=$(t "$@" 2>$d/.err); rc=$?; err=$(tail -1 $d/.err)
  print -- "  $label: rc $rc, out ${out%%$'\n'*} | ${err[1,110]}"; }
for acc in none bgzf all; do
  [[ $acc = none ]] && unset SAMTOOLS_RS_ACCEL || export SAMTOOLS_RS_ACCEL=$acc
  print "== SAMTOOLS_RS_ACCEL=$acc"
  for th in 0 2; do a=(); (( th )) && a=(-@ $th)
    run "cut.bam two regions before the cut -@$th" $S view $a -c $d/cut.bam c1:1-10 c1:6000-6010
    run "cut.bam second region past the cut -@$th" $S view $a -c $d/cut.bam c1:1-10 c1:500000-500010
    run "mixed.bam (BGZF then gzip) -@$th" $S view $a -c $d/mixed.bam
    run "trunc200.bam flagstat -@$th" $S flagstat $a $d/trunc200.bam
    run "cuthdr.cram view -c -@$th" $S view $a -c $d/cuthdr.cram
    run "cutslice.cram view -c -@$th" $S view $a -c $d/cutslice.cram
    run "cuthdr.cram two regions -@$th" $S view $a -c $d/cuthdr.cram c1:1-10 c1:1500000-1500010
  done
done
unset SAMTOOLS_RS_ACCEL
print "== bad.sam (bad line after record 150,000), unique records over a slow pipe, 3 runs"
for th in 0 1 2 4; do a=(); (( th )) && a=(-@ $th)
  print "  -@$th: $(for i in 1 2 3; do $S view $a $d/bad.sam 2>/dev/null | (sleep 1; uniqn); done | tr '\n' ' ')"
done
print "== oracle ($O) without threads"
run "cut.bam two regions before the cut" $O view -c $d/cut.bam c1:1-10 c1:6000-6010
run "cut.bam second region past the cut" $O view -c $d/cut.bam c1:1-10 c1:500000-500010
run "mixed.bam" $O view -c $d/mixed.bam
run "trunc200.bam flagstat" $O flagstat $d/trunc200.bam
run "cuthdr.cram view -c" $O view -c $d/cuthdr.cram
run "cutslice.cram view -c" $O view -c $d/cutslice.cram
run "cuthdr.cram two regions" $O view -c $d/cuthdr.cram c1:1-10 c1:1500000-1500010
print "  bad.sam: $($O view $d/bad.sam 2>/dev/null | uniqn)"
