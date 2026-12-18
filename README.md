# hts-tla

TLA+ models of htslib's threaded I/O, checked with TLC. They look for where the threads hang, lose records
or report an error differently from run to run, and for whether a proposed fix closes the problem. Every
counterexample was then reproduced on htslib 1.25 (samtools 1.25 where it shows there). Develop at
[0ce6f9f](https://github.com/samtools/htslib/tree/0ce6f9fce842e6108b759b88b48efdf25ca43af4) has the same
code. The overview is in [samtools/htslib#2246](https://github.com/samtools/htslib/issues/2246).

| Module | Code (htslib 1.25) | Properties |
|---|---|---|
| [BgzfMtReader.tla](BgzfMtReader.tla) | bgzf.c `bgzf_mt_reader`, `bgzf_read_block`, `bgzf_check_EOF`, `bgzf_seek_common`, `mt_destroy`; thread_pool.c dispatch, result queue, reset, destroy | `NoAbort`, `InOrder`, `NoSilentLoss`, `NoFalseError`, deadlock, `Terminates` |
| [SamMtRead.tla](SamMtRead.tla) | sam.c `sam_dispatcher_read`, `sam_parse_worker`, the threaded branch of `sam_read1`, `sam_state_destroy` | `NoGoodChunkLost`, `ErrnoSet`, `RightEnd`, `NoSpin`, `Terminates` |
| [SamMtWrite.tla](SamMtWrite.tla) | sam.c `sam_dispatcher_write`; hfile `hwrite`, `hwrite2`, `flush_buffer`, `hflush`; samtools' `hts_flush` before an error message | `OutIsPrefix`, `Complete`, `Terminates` |
| [BgzfMtWriter.tla](BgzfMtWriter.tla) | bgzf.c `mt_queue`, `bgzf_idx_push`, `bgzf_flush`/`mt_flush_queue`, `bgzf_close`, `bgzf_mt_writer`, `bgzf_idx_flush`; one failed write anywhere | `InOrderOnce`, `CompleteIfOk`, `ErrorReported`, `IdxMatch`, `NoLeftoverThread`, `Terminates` |
| [PoolShared.tla](PoolShared.tla) | thread_pool.c at the level of single signals (`pending_c`, `t_stack`, `wake_next_worker`, `input_not_full_c`, `output_avail_c`, the timed waits), two process queues on one pool as samtools' `-@` sets it up | deadlock, `NoIdlePool`, `NoLostSignal`, `Terminates` (with the timeouts switched off) |
| [CramMtRead.tla](CramMtRead.tla) | cram/cram_decode.c `cram_next_slice` (read-ahead, `fd->ooc`, `fd->job_pending`), `cram_read_container`/`cram_read_slice` failures, `cram_eof`, `hts_close`'s warning | `RightEnd`, `NoGoodSliceLost`, `WarnsWithoutEof`, `Terminates` |

## Running the models

```sh
python3 -I gen.py          # cases.txt -> mc/NAME.tla + mc/NAME.cfg (TLC's cfg files cannot hold tuples)
./run.sh b_seek_orig ...   # TLC in docker (eclipse-temurin:21-jre); writes out/NAME.txt
python3 -I trace.py out/b_seek_orig.txt   # the counterexample, one line per step, changed variables only
```

`run.sh` expects `tla2tools.jar` in `~/.cache/tla-tools` (or `TLA_TOOLS_DIR`). Deadlock checking stays on,
so a state where no thread can move is reported as a hang. [results.md](results.md) has every case's
outcome. A case named `*_orig` is the code as it is, and the others are the fix variants:
- BGZF `fix2234`: the patch proposed in samtools/htslib#2234;
- BGZF `fixall`: [patches/threads-fix.diff](patches/threads-fix.diff);
- SAM `fix`: the same patch;
- writer `lock`, `drain` and `skip`: the options in samtools/htslib#2243;
- CRAM reader `fix`: [patches/cram-read-fix.diff](patches/cram-read-fix.diff);
- BGZF writer `fix`: [patches/pool-close-join.diff](patches/pool-close-join.diff).

## What the models take as given

- Each stretch the C runs under `command_m` without waiting is one action. `pthread_cond_wait` on
  `command_c` is modelled as it is: joining the wait set and releasing the mutex happen in one step, a
  signal takes out one waiter (any one), a broadcast takes out all of them, and a signal with no waiter is
  lost. Spurious wake-ups are not modelled.
- The thread pool's own condition variables (`input_not_full_c`, `output_avail_c`, the workers'
  `pending_c`) are waits on their predicates: `next_result_wait` polls every 10 s, and dispatch is woken
  by every change it waits for. A worker takes the input's head while `qsize - n_output > n_processing`,
  and running jobs finish in any order.
- The flush in `hts_tpool_process_reset` is one step, because workers do not need `command_m` to finish.
- SAM text: a chunk is parsed whole or not at all, so it is one unit, and `sam_read1` looks at shared state
  only between chunks.
- hFILE: `hwrite` is three steps: load `begin` and the room, `memcpy` there, then `begin += n` on the
  current `begin`. Each `write(2)` in `flush_buffer` may write only part of what it is asked to, as a pipe
  may.
- Bounds: two or three blocks or chunks, queues of one to four, one or two workers. A passing case means
  there is no counterexample within those bounds. It is not a proof about the C code.

## Reproducing on the real code

```sh
cd repro
SAMTOOLS=samtools BGZIP=bgzip ./inputs.sh data           # samtools and bgzip 1.25
./build.sh stock /path/to/htslib-1.25-prefix             # or a built htslib source tree (its libhts.a)
./build.sh fix   /path/to/htslib-1.25-with-threads-fix   # patches/threads-fix.diff applied
./run.sh stock; ./run.sh fix                             # repro/results/ has our runs, including p2234, wide and fixwide
```

- `build.sh` links `count`, `regions` and `spin` statically against `libhts.a`. Set `LIBS` to what your
  libhts needs, by default `-ldeflate -lz -lm -lbz2 -lpthread`.
- [failmalloc.c](repro/failmalloc.c) (macOS, `DYLD_INSERT_LIBRARIES`) fails the `FAIL_AT`-th 64-byte
  `malloc` made off the main thread. In these programs those are the pool's job structs.
- [patches/widen-sam-eof.diff](patches/widen-sam-eof.diff) inserts a 200 ms sleep into the window of the
  SAM dispatcher's spin, and does nothing else.
- [patches/issue-2234.diff](patches/issue-2234.diff) is the patch proposed in samtools/htslib#2234.
- CRAM: `inputs-cram.sh` cuts a 400,000-record CRAM in a container header, at a container boundary,
  inside a slice and inside a compression header; `run-cram.sh NAME` reads them. `inputs-cram-ref.sh`
  and `cram-write.c` are samtools/htslib#2244's inputs and writer.
- The BGZF writer: `run-pool.sh HTSLIB` runs `pool-write.c` (a shared pool, as `samtools view -@ 2 -b`)
  with [failwrite.c](repro/failwrite.c), a shim that makes `write(2)` fail with ENOSPC at a chosen byte.
  `pool-stall-sweep.sh` looks for stalls that only a pool timeout ends.
- `run-rs.sh SAMTOOLS ORACLE` runs these scenarios through any samtools command line, here samtools-rs.
- [patches/widen-bgzf-cut.diff](patches/widen-bgzf-cut.diff) makes the reader thread sleep 300 ms when it
  meets the cut block, so that a seek is waiting when the thread fails. With it, `./run-cut.sh stock p2234 fix`
  (builds named `stockcut`, `p2234cut` and `fixcut`) shows a hang, an `abort()` and an error, each in 10 runs
  of 10. Without the sleep, the `abort()` with #2234's patch needs that timing by chance: we saw it in 5 of
  120 runs.

Our runs were on macOS 27 (Apple M4 Pro), with htslib and samtools 1.25 built from the release tarballs
with libdeflate 1.27.

## Findings

| Finding | Model cases | Issue |
|---|---|---|
| `bgzf_check_EOF` hangs on a file cut in its first block | `b_2234*` | [htslib#2234](https://github.com/samtools/htslib/issues/2234) |
| `bgzf_seek` hangs, or `abort()`s with #2234's patch, once the reader thread has met a damaged block | `b_seek_*` | [htslib#2234, comment](https://github.com/samtools/htslib/issues/2234#issuecomment-7839830869) |
| A BGZF file that goes on as plain gzip cannot be read with threads | `b_mt_*`, `b_mteof_*` | [htslib#2247](https://github.com/samtools/htslib/issues/2247) |
| A failed allocation in the reader thread silently skips blocks | `b_oom_*` | [htslib#2249](https://github.com/samtools/htslib/issues/2249) |
| Threaded SAM reading: `errno` after -2 depends on timing | `s_errno_orig1`, `s_bad_orig2` | [htslib#2241](https://github.com/samtools/htslib/issues/2241) |
| Threaded SAM reading drops chunks it has already parsed when a later line fails | `s_bad_orig1`, `s_io_*`, `s_bad_fix` | [htslib#2248](https://github.com/samtools/htslib/issues/2248) |
| The SAM dispatcher can spin until close after EOF | `s_spin_orig` | [htslib#2250](https://github.com/samtools/htslib/issues/2250) |
| `hts_flush` races the threaded SAM writer | `w_*` | [htslib#2243](https://github.com/samtools/htslib/issues/2243) |
| A CRAM cut in a container header reads as a clean EOF with threads | `cr_hdrcut_*` | [htslib#2238](https://github.com/samtools/htslib/issues/2238), [comment](https://github.com/samtools/htslib/issues/2238#issuecomment-7840756479) |
| A CRAM cut at a container boundary loses its "EOF marker is absent" warning with threads | `cr_noeof_*` | [htslib#2251](https://github.com/samtools/htslib/issues/2251) |
| A read error inside a CRAM slice or compression header drops the slices read ahead before it | `cr_slicecut_*` | [htslib#2252](https://github.com/samtools/htslib/issues/2252) |
| A spurious "outside the header range" when writing CRAM with threads | (comment) | [htslib#2244](https://github.com/samtools/htslib/issues/2244), [comment](https://github.com/samtools/htslib/issues/2244#issuecomment-7840757011) |

[patches/threads-fix.diff](patches/threads-fix.diff) fixes the BGZF and SAM findings except
samtools/htslib#2243. [patches/cram-read-fix.diff](patches/cram-read-fix.diff) fixes the three CRAM reading
ones and [patches/cram-write-range.diff](patches/cram-write-range.diff) is samtools/htslib#2244's patch. They apply to
1.25 and to develop, and with each `make check` passes.

What did not turn up a defect:

- **The shared pool.** Two process queues on one pool, as `samtools view -@` sets them up, at the level of
  single signals and with the 10 s timed wait switched off: no deadlock, no state where work waits while
  every worker sleeps, and no progress that only a timeout brings (up to 2 workers, 3 blocks, qsize 1-4). On
  the real code, 450 runs of `view`, `sort` and `--write-index` at `-@ 1/2/4` showed no 1 s or 10 s stalls
  ([results](repro/results/pool-stall-sweep.txt)). The model does find a second `wake_next_worker` signal to
  the same sleeping worker being lost (`p_w2q4_lost`): fewer workers busy for a while, not a hang. Not
  measured on the real code.
- **BGZF writing.** A failed write of any block reaches `bgzf_write` or `hts_close`; blocks come out in
  order and once each; the on-the-fly index matched `samtools index` byte for byte in 9 runs of 9. In 1.25,
  a failed write of the EOF block in `bgzf_close` returns without joining the writer thread
  (`wr_eof`; [results](repro/results/pool-stock.txt)); develop already fixes that (c137f9a941, "Make
  bgzf_close() release its resources when writing fails"), as does [patches/pool-close-join.diff](patches/pool-close-join.diff) for 1.25.
- **samtools-rs** (`run-rs.sh`): with threads it gives the no-threads result for every BGZF and SAM
  finding above, but it reads a CRAM cut in a container header as a clean EOF with threads, as htslib does.

MIT (LICENSE), the same terms as htslib itself, so the patches and programs can be used there.
