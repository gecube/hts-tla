#!/bin/zsh
# ./run.sh NAME...  : TLC on mc/NAME.tla with mc/NAME.cfg (python3 gen.py writes them from cases.txt);
# out/NAME.txt each. TLC in docker (eclipse-temurin:21-jre; no Java on this Mac). Deadlock checking stays
# on: a state where no thread can move is a hang.
set -eu
cd ${0:A:h}
python3 -I gen.py > /dev/null
tools=${TLA_TOOLS_DIR:-$HOME/.cache/tla-tools}
mkdir -p out
for name in "$@"; do
  docker run --rm -v "$PWD":/spec:ro -v "$tools":/tools:ro -w /tmp eclipse-temurin:21-jre sh -c "
    mkdir -p /tmp/w && cp /spec/*.tla /spec/mc/$name.tla /spec/mc/$name.cfg /tmp/w/ && cd /tmp/w &&
    java -Xmx2g -XX:+UseParallelGC -cp /tools/tla2tools.jar tlc2.TLC -workers ${WORKERS:-4} \
      -metadir /tmp/w/st -config $name.cfg $name.tla" > out/$name.txt 2>&1 || true
  print -- "== $name: $(grep -m1 -E '^Error:|No error has been found|deadlock|Temporal properties were violated|is violated' out/$name.txt)"
done
