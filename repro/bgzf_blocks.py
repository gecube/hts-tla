import sys, struct, zlib
# Print BGZF blocks: index, compressed offset, csize, usize, and the first BAM record's POS that starts in it.
data = open(sys.argv[1], "rb").read()
off, blocks, ubuf = 0, [], b""
while off < len(data):
    bsize = struct.unpack_from("<H", data, off + 16)[0] + 1
    u = zlib.decompress(data[off + 18: off + bsize - 8], -15)
    blocks.append((off, bsize, len(ubuf), len(u)))
    ubuf += u
    off += bsize
# walk BAM records
p = 4; l_text = struct.unpack_from("<i", ubuf, p)[0]; p += 4 + l_text
n_ref = struct.unpack_from("<i", ubuf, p)[0]; p += 4
for _ in range(n_ref):
    ln = struct.unpack_from("<i", ubuf, p)[0]; p += 4 + ln + 4
starts = {}
while p + 4 <= len(ubuf):
    bs = struct.unpack_from("<i", ubuf, p)[0]
    pos = struct.unpack_from("<i", ubuf, p + 8)[0]
    starts.setdefault(p, pos)
    p += 4 + bs
recs = sorted(starts.items())
import bisect
keys = [k for k, _ in recs]
lim = int(sys.argv[2]) if len(sys.argv) > 2 else 8
for i, (co, cs, uo, us) in enumerate(blocks[:lim]):
    j = bisect.bisect_left(keys, uo)
    first = recs[j][1] + 1 if j < len(recs) and keys[j] < uo + us else None
    print(i, co, cs, uo, us, "firstpos", first)
print("blocks", len(blocks))
