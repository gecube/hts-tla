#!/bin/zsh
# ./run-pool.sh HTSLIB [DATA]: the BGZF writer's error paths with a shared pool, as samtools view -@ 2 -b sets it up.
# HTSLIB: an installed prefix or a built source tree (its libhts.a). macOS (DYLD_INSERT_LIBRARIES, task_threads).
# A thread left over after hts_close and hts_tpool_destroy shows as "after hts_tpool_destroy 2" (1 is right).
set -eu
cd ${0:A:h}; mkdir -p bin; h=${1:A} d=${2:-data}
if [[ -f $h/include/htslib/sam.h ]]; then inc=$h/include lib=$h/lib/libhts.a; else inc=$h lib=$h/libhts.a; fi
LIBS=${LIBS:--ldeflate -lz -lm -lbz2 -lpthread}
cc -O1 -I$inc -o bin/pool-write pool-write.c $lib ${=LIBS}
cc -O1 -dynamiclib -o bin/failwrite.dylib failwrite.c
size=$(bin/pool-write $d/good.bam $d/pool-ok.bam 2 >/dev/null; wc -c < $d/pool-ok.bam | tr -d ' ')
print "== no failure:           $(bin/pool-write $d/good.bam $d/pool-ok.bam 2 2>&1 | tr '\n' ' ')"
for fa in $((size / 2)) $((size - 28)); do
  print "== disk full at $fa of $size bytes: $(DYLD_INSERT_LIBRARIES=bin/failwrite.dylib FAIL_SUFFIX=/pool-fail.bam FAIL_AFTER=$fa \
    bin/pool-write $d/good.bam $d/pool-fail.bam 2 2>&1 | tr '\n' ' ')"
done
