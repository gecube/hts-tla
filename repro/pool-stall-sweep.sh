#!/bin/zsh
# Times samtools commands that put input and output on one pool; a run far above the median is a stall.
O=${SAMTOOLS_PREFIX:-/usr/local}/bin; D=${0:A:h}/data; T=${0:A:h}/data/stall; mkdir -p $T
typeset -A cmds
for th in 1 2 4; do
  for kind in view-bam view-idx view-sam markdup-free sort; do
    times=()
    for i in {1..30}; do
      case $kind in
        view-bam) c=($O/samtools view -@ $th -b -o $T/o.bam $D/good.bam) ;;
        view-idx) c=($O/samtools view -@ $th -b --write-index -o $T/o2.bam##idx##$T/o2.bam.csi $D/good.bam) ;;
        view-sam) c=($O/samtools view -@ $th -o $T/o.sam $D/good.bam) ;;
        markdup-free) c=($O/samtools view -@ $th -u $D/good.sam -o $T/o3.bam) ;;
        sort) c=($O/samtools sort -@ $th -m 4M -T $T/srt -o $T/s.bam $D/good.bam) ;;
      esac
      s=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
      perl -e 'alarm 60; exec @ARGV' ${c[@]} 2>/dev/null; rc=$?
      e=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
      times+=($(( e - s )))
      [[ $rc != 0 ]] && print "  rc $rc: ${c[*]}"
    done
    sorted=(${(on)times})
    print "$kind -@$th: min ${sorted[1]} median ${sorted[15]} max ${sorted[30]}"
  done
done
