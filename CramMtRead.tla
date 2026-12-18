----------------------------- MODULE CramMtRead -----------------------------
(***************************************************************************)
(* htslib 1.25's threaded CRAM reader (cram/cram_decode.c).                *)
(*                                                                         *)
(* There is no reader thread: the caller's cram_next_slice reads           *)
(* containers and slices itself (cram_read_container, cram_read_slice) and *)
(* hands each slice to the pool (cram_decode_slice_mt -> dispatch2 with    *)
(* nonblock set, so a full queue leaves the job in fd->job_pending). It    *)
(* reads ahead until a job is pending, the input is out of containers      *)
(* (fd->ooc) or more than qsize results wait (hts_tpool_process_len), then *)
(* takes the next result in order (hts_tpool_next_result_wait). sam_read1  *)
(* returns -1 if cram_eof(fd) is set and -2 if not; hts_close warns        *)
(* "EOF marker is absent" when fd->eof is 2.                               *)
(*                                                                         *)
(* cram_read_container sets fd->eof: 1 at the end after the EOF container, *)
(* 2 at an end without one, 0 when the file ends inside a container header *)
(* (cram_io.c cram_read_container). One slice per container here.          *)
(*                                                                         *)
(* The pool is as in BgzfMtReader: a worker takes the input's head while   *)
(* qsize - n_output > n_processing, NWorkers of them, finishing in any     *)
(* order; results come back in order.                                      *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
  Slices,   \* the slices in order: "ok"; "cut" (the file is cut inside it, or inside its container's compression
            \* header: cram_read_slice or cram_read_block fails);
            \* "bad" (its decode job fails: exit_code != 0)
  End,      \* after the last slice: "eof" (the EOF container), "none" (the file just ends), "hdrcut" (cut in a container header)
  QSize,    \* the decode queue's qsize (2 x threads in cram_set_voption)
  NWorkers,
  Variant   \* "orig"; "fix2238" (htslib#2238's patch); "fixall" (below)

\* fix2238: running out of containers sets ooc = 2, and at the end fd->eof is set to 1 only for ooc = 1 (the end
\* of a range), so what cram_read_container said is kept.
\* fixall: also a read error during the read-ahead (cram_read_slice, the compression header) sets ooc = 3 and
\* breaks, so the slices already queued come back first, and the error is returned (eof 0) when they are done.
Fix2238 == Variant \in {"fix2238", "fixall"}
FixAll  == Variant = "fixall"

VARIABLES
  mpc,      \* "ahead" (the read-ahead loop of cram_next_slice), "take" (waiting for the next result), "done"
  pos,      \* the next slice to read
  pending,  \* fd->job_pending: a slice, or 0
  ooc,      \* fd->ooc: 0; 1 out of containers (as the code sets it); 2 (fix: out of containers, eof says why); 3 (fixall: a read error)
  eofv,     \* fd->eof
  q,        \* the decode queue in order: <<[c, s]>>, s = "in" | "proc" | "done"
  got,      \* the slices whose records the caller got
  ret       \* how sam_read1 ended: "none", "eof" (-1), "err" (-2)

vars == <<mpc, pos, pending, ooc, eofv, q, got, ret>>

Init == mpc = "ahead" /\ pos = 1 /\ pending = 0 /\ ooc = 0 /\ eofv = 0 /\ q = <<>> /\ got = <<>> /\ ret = "none"

Count(st) == Cardinality({i \in 1..Len(q) : q[i].s = st})
Hd == q[1]

\* The read-ahead loop's exits after a dispatch: a job pending, or more than qsize results waiting.
AfterDispatch(p) == IF p # 0 \/ Count("done") > QSize THEN "take" ELSE "ahead"

\* cram_decode_slice_mt with nonblock: queue the job, or keep it in fd->job_pending if n_input >= qsize.
Dispatch(c) ==
  IF Count("in") >= QSize
    THEN pending' = c /\ UNCHANGED q
    ELSE q' = Append(q, [c |-> c, s |-> "in"]) /\ pending' = 0

\* The end of the reading: sam_read1 returns -1 if fd->eof is set, else -2.
Finish(e) == eofv' = e /\ ret' = (IF e # 0 THEN "eof" ELSE "err") /\ mpc' = "done"

-----------------------------------------------------------------------------
\* cram_next_slice's read-ahead loop, one slice per step.
MAhead ==
  /\ mpc = "ahead"
  /\ IF pending # 0
       THEN /\ Dispatch(pending)
            /\ mpc' = IF Count("in") >= QSize THEN "take" ELSE AfterDispatch(0)
            /\ UNCHANGED <<pos, ooc, eofv, got, ret>>
     ELSE IF ooc # 0
       THEN mpc' = "take" /\ UNCHANGED <<pos, pending, ooc, eofv, q, got, ret>>
     ELSE IF pos > Len(Slices)
       THEN \* cram_read_container returns NULL; with a pool: fd->ooc = 1 (fix: 2); break.
            /\ eofv' = CASE End = "eof" -> 1 [] End = "none" -> 2 [] End = "hdrcut" -> 0
            /\ ooc' = IF Fix2238 THEN 2 ELSE 1
            /\ mpc' = "take"
            /\ UNCHANGED <<pos, pending, q, got, ret>>
     ELSE IF Slices[pos] = "cut"
       THEN \* cram_read_slice (or the compression header's cram_read_block) fails: return NULL (fd->eof is 0 from the
            \* container read): sam_read1 -2.
            IF FixAll
              THEN ooc' = 3 /\ eofv' = 0 /\ mpc' = "take" /\ UNCHANGED <<pos, pending, q, got, ret>>
              ELSE Finish(0) /\ UNCHANGED <<pos, pending, ooc, q, got>>
     ELSE /\ Dispatch(pos)
          /\ pos' = pos + 1
          /\ mpc' = AfterDispatch(IF Count("in") >= QSize THEN pos ELSE 0)
          /\ eofv' = 0     \* cram_read_container succeeded
          /\ UNCHANGED <<ooc, got, ret>>

\* After the loop: out of containers and the queue empty: the end; else the next result in order.
MTake ==
  /\ mpc = "take"
  /\ IF ooc # 0 /\ q = <<>> /\ pending = 0
       THEN IF ~Fix2238 THEN Finish(1) /\ UNCHANGED <<pos, pending, ooc, q, got>>
            ELSE Finish(IF ooc = 1 THEN 1 ELSE eofv) /\ UNCHANGED <<pos, pending, ooc, q, got>>
     ELSE /\ Len(q) > 0 /\ Hd.s = "done"
          /\ q' = Tail(q)
          /\ IF Slices[Hd.c] = "bad"
               THEN Finish(0) /\ UNCHANGED <<pos, pending, ooc, got>>          \* "Slice decode failure": fd->eof = 0
               ELSE got' = Append(got, Hd.c) /\ mpc' = "ahead" /\ UNCHANGED <<pos, pending, ooc, eofv, ret>>

Main == MAhead \/ MTake

\* The pool's workers.
WTake ==
  /\ Count("in") > 0 /\ Count("proc") < NWorkers /\ QSize - Count("done") > Count("proc")
  /\ LET i == CHOOSE i \in 1..Len(q) : q[i].s = "in" /\ \A j \in 1..i-1 : q[j].s # "in"
     IN q' = [q EXCEPT ![i].s = "proc"]
WFinish == \E i \in 1..Len(q) : q[i].s = "proc" /\ q' = [q EXCEPT ![i].s = "done"]
Worker == (WTake \/ WFinish) /\ UNCHANGED <<mpc, pos, pending, ooc, eofv, got, ret>>

Finished == mpc = "done" /\ UNCHANGED vars
Next == Main \/ Worker \/ Finished
Spec == Init /\ [][Next]_vars /\ WF_vars(Main) /\ WF_vars(Worker)

-----------------------------------------------------------------------------
Damaged == End = "hdrcut" \/ \E i \in 1..Len(Slices) : Slices[i] # "ok"
FirstBad == IF \E i \in 1..Len(Slices) : Slices[i] # "ok"
              THEN CHOOSE i \in 1..Len(Slices) : Slices[i] # "ok" /\ \A j \in 1..i-1 : Slices[j] = "ok"
              ELSE Len(Slices) + 1

\* As without threads: the reading ends in -2 exactly when the file is damaged.
RightEnd == mpc = "done" => (ret = "err" <=> Damaged)

\* As without threads: every slice before the first damaged one comes back, in order.
NoGoodSliceLost == mpc = "done" => got = [i \in 1..FirstBad - 1 |-> i]

\* As without threads: a sound file that ends without the EOF container leaves fd->eof at 2, so hts_close warns.
WarnsWithoutEof == (mpc = "done" /\ ~Damaged /\ End = "none") => eofv = 2

Terminates == <>(mpc = "done")
=============================================================================
