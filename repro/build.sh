#!/bin/zsh
# ./build.sh NAME HTSLIB   builds count-NAME, regions-NAME and spin-NAME in ./bin against HTSLIB: an installed
# prefix (include/, lib/libhts.a) or a built htslib source tree (its libhts.a). Also bin/failmalloc.dylib (macOS).
# LIBS: what libhts.a needs (default: libdeflate, zlib, bzip2; add -llzma or -lcurl if htslib was built with them).
set -eu
cd ${0:A:h}; mkdir -p bin
name=$1 h=${2:A}
if [[ -f $h/include/htslib/sam.h ]]; then inc=$h/include lib=$h/lib/libhts.a; else inc=$h lib=$h/libhts.a; fi
LIBS=${LIBS:--ldeflate -lz -lm -lbz2 -lpthread}
for p in count regions spin; do cc -O1 -I$inc -o bin/$p-$name $p.c $lib ${CFLAGS_EXTRA:-} ${=LIBS}; done
[[ $(uname) = Darwin ]] && cc -O1 -dynamiclib -o bin/failmalloc.dylib failmalloc.c
ls bin
