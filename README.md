# hts-tla

TLA+ models of htslib 1.25's threaded I/O, checked with TLC: where the threads hang, lose data or report
errors differently from run to run, and whether a proposed fix closes it. Each finding was then tried on
the real samtools 1.25 / htslib 1.25 (the hts-ports oracle build). Local only.

| Module | Code (htslib 1.25) | Properties |
|---|---|---|
| `BgzfMtReader.tla` | bgzf.c `bgzf_mt_reader`, `bgzf_read_block`, `bgzf_check_EOF`, `bgzf_seek_common`, `mt_destroy`; thread_pool.c dispatch, result queue, reset, destroy | `NoAbort`, `InOrder`, `NoSilentLoss`, `NoFalseError`, deadlock, `Terminates` |
| `SamMtRead.tla` | sam.c `sam_dispatcher_read`, `sam_parse_worker`, the threaded branch of `sam_read1`, `sam_state_destroy` | `NoGoodChunkLost`, `ErrnoSet`, `RightEnd`, `NoSpin`, `Terminates` |
| `SamMtWrite.tla` | sam.c `sam_dispatcher_write`; hfile `hwrite`, `hwrite2`, `flush_buffer`, `hflush`; samtools' `hts_flush` before an error message | `OutIsPrefix`, `Complete`, `Terminates` |

```sh
python3 -I gen.py          # cases.txt -> mc/NAME.tla + mc/NAME.cfg (TLC's cfg cannot hold tuples)
./run.sh b_seek_orig ...   # TLC in docker (eclipse-temurin:21-jre); out/NAME.txt
python3 -I trace.py out/b_seek_orig.txt   # the counterexample, one line per step, changed variables only
```

`results.md` has every case's outcome. Deadlock checking stays on: a state where no thread can move is a
hang.

## What the models take as given

- Each stretch the C runs under `command_m` without waiting is one action. `pthread_cond_wait` on
  `command_c` is modelled as it is: joining the wait set and releasing the mutex happen in one step, a
  signal takes out one waiter (any one), a broadcast all of them, and a signal with no waiter is lost.
  Spurious wake-ups are not modelled.
- The thread pool's own condition variables (`input_not_full_c`, `output_avail_c`, the workers'
  `pending_c`) are awaits on their predicates: `next_result_wait` polls every 10 s and dispatch is woken by
  every change it waits for. A worker takes the input's head while `qsize - n_output > n_processing`;
  running jobs finish in any order.
- `hts_tpool_process_reset`'s flush is one step (workers do not need `command_m` to finish).
- SAM text: a chunk is parsed whole or not at all, so it is one unit; `sam_read1` looks at shared state
  only between chunks.
- hFILE: `hwrite` is three steps (load `begin` and the room, `memcpy` there, `begin += n` on the current
  `begin`); each `write(2)` in `flush_buffer` may write part of what is asked, as a pipe may.

## Findings

Model result, then what the real samtools/htslib 1.25 did (macOS arm64, M4 Pro).

1. **#2234, check_EOF** (`b_2234*`): reproduced. The issue's patch (CLOSE + broadcast on the error path)
   holds for `bgzf_check_EOF`.
2. **`bgzf_seek` after or during the reader's death** (`b_seek_*`): deadlock in 1.25; with #2234's patch
   alone, a seek waiting when the reader fails reaches `abort()` (`NoAbort`). `fixall` (seek returns -1
   on CLOSE, checked before it sets SEEK and in its loop) holds. Real code: a cut BAM with its old index,
   `samtools view -@ 2 cut.bam c1:1-10 c1:6000-6010`, both regions before the cut, hangs 20 runs of 20
   (also with the second region past the cut: 20 of 20); without `-@` it exits 0 (or with an error when
   the region lies past the cut). #2234 described this path from reading only.
3. **BGZF that goes on as a plain gzip member** (`b_mt_*`): the `BGZF_ERR_MT` fallback to reading
   without threads can never work: the reader returns `&j->errcode` (non-NULL), so `mt_destroy` returns
   -1 and `bgzf_read_block` fails. Real code: a BAM whose second half is a plain gzip member reads all
   400,000 records without threads and fails at the switch with `-@ 1`, `2` and `4` every time
   ("Read block operation failed with error 4"). `bgzf_check_EOF` or `bgzf_seek` waiting when the reader
   leaves this way hangs (`b_mteof_*`), with #2234's patch too (it covers only the error path).
4. **Allocation failure in the reader** (`b_oom_*`): `pool_alloc` or the dispatch's `malloc` failing makes
   the reader return NULL; the caller then reads on without threads from where the reader had got to,
   skipping the blocks it had read but not handed over (`InOrder`). OOM only; not tried.
5. **#2241, errno** (`s_errno_orig1`, `s_bad_orig2`): reproduced: `sam_read1` returns -2 with errno set
   (the early `fd->errcode` check) or left alone (the NULL result), by timing.
6. **Threaded SAM reading drops good chunks before an error** (`s_bad_orig1`, `s_io_orig`): the early
   `fd->errcode` check fires as soon as any worker has latched an error, so chunks already parsed but
   not yet taken are dropped; the dispatcher's read error shuts the queue down, which drops them too.
   Real code (`count`, a consumer that pauses 2 ms every 1,000 records; the bad line follows record
   150,000, serial gives 150,001): `-@ 1` 144,679 records, `-@ 2` 135,791, `-@ 4` 118,015, every run;
   with a fast consumer `-@ 4` gave 118,015, 122,459 or 140,235. Known row 27 counted only the bad
   chunk's own records. The `fix` variant (take results in order and look at `fd->errcode` only at the
   NULL result; dispatch the NULL marker after a read error instead of shutting down) holds.
7. **The SAM dispatcher spinning after EOF** (`s_spin_orig`): reachable in the model (`sam_read1` sets
   `SAM_AT_EOF` without a signal; if that lands before the dispatcher's first wait, its EOF loop never
   waits again until close). Not seen on the real code in 450 runs (`spin2`): the window is a few
   instructions. Theoretical.
8. **#2243, `hts_flush` racing the threaded SAM writer** (`w_orig*`): reproduced: records twice and cut
   lines. All three fixes hold: a mutex around the writer's `hwrite` and `hflush` (`w_lock`), `hts_flush`
   waiting until the writer has written every dispatched chunk (`w_drain`), samtools not flushing a
   threaded output (`w_skip`).

Test programs and inputs for the runs above are in repro/ (`count.c`, `spin.c`,
`bgzf_blocks.py`); the commands are in the findings.
