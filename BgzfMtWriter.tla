---------------------------- MODULE BgzfMtWriter ----------------------------
(***************************************************************************)
(* htslib 1.25's threaded BGZF writer (bgzf.c): the caller's mt_queue      *)
(* (bgzf_write / lazy_flush), bgzf_idx_push, bgzf_flush -> mt_flush_queue  *)
(* and bgzf_close (the EOF block, bgzf_close_mt -> mt_destroy), and the    *)
(* writer thread bgzf_mt_writer (results in order, bgzf_idx_flush, hwrite, *)
(* the final hflush), with the encode queue of thread_pool.c between them. *)
(*                                                                         *)
(* One write can fail (ENOSPC, EIO): FailAt = k fails the writer thread's  *)
(* hwrite of block k (1..NB); FailAt = NB + 1 fails the caller's write of  *)
(* the EOF block or its hflush in bgzf_close; 0 = none. A failed           *)
(* bgzf_write makes the caller stop writing and close, as samtools does.   *)
(*                                                                         *)
(* The pool is as in BgzfMtReader: dispatch waits while n_input >= qsize,  *)
(* a worker takes the input's head while qsize - n_output > n_processing,  *)
(* running jobs finish in any order, next_result_wait returns NULL once    *)
(* the queue is shut down. Index entries: the caller pushes one for each   *)
(* block before queueing it (block_number = blocks queued so far); the     *)
(* writer gives them the address it has reached when it writes that block.*)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
  NB,      \* blocks the caller writes
  QSize,   \* the encode queue's qsize
  NW,      \* pool threads (how many jobs can run at once)
  FailAt,  \* see above
  Fix      \* bgzf_close tidies the threads (bgzf_close_mt) on every failure path before it returns -1

VARIABLES
  q, qShut,      \* encode queue: <<[b, s]>>, s = "in" | "proc" | "done"
  jp,            \* mt->jobs_pending
  mb,            \* mt->block_number: blocks queued
  cache,         \* idx_cache: block numbers of the pushed entries not yet given an address
  addr,          \* [block -> address] given by bgzf_idx_flush; -1 = none
  bw,            \* mt->block_written
  baddr,         \* mt->block_address, in blocks
  written,       \* the blocks in the file, in order
  eof,           \* the EOF block is in the file
  mpc, mret, mwerr,   \* caller: pc, bgzf_close's result, a bgzf_write returned -1
  xpc, xret      \* writer thread: pc, its return ("none", "null", "err")

vars == <<q, qShut, jp, mb, cache, addr, bw, baddr, written, eof, mpc, mret, mwerr, xpc, xret>>

Init ==
  /\ q = <<>> /\ qShut = FALSE /\ jp = 0 /\ mb = 0 /\ cache = <<>> /\ addr = [b \in 0..NB-1 |-> -1]
  /\ bw = 0 /\ baddr = 0 /\ written = <<>> /\ eof = FALSE
  /\ mpc = "push" /\ mret = "none" /\ mwerr = FALSE /\ xpc = "get" /\ xret = "none"

Count(st) == Cardinality({i \in 1..Len(q) : q[i].s = st})
\* hts_tpool_process_destroy: no more input, reset (drops queued jobs and results), shutdown.
Destroy == q' = <<>> /\ qShut' = TRUE

-----------------------------------------------------------------------------
\* The caller

\* bgzf_idx_push for a record in the block being filled.
MPush ==
  /\ mpc = "push"
  /\ cache' = Append(cache, mb) /\ mpc' = "queue"
  /\ UNCHANGED <<q, qShut, jp, mb, addr, bw, baddr, written, eof, mret, mwerr, xpc, xret>>

\* mt_queue: block_number++, pool_alloc, jobs_pending++, dispatch3 (waits while n_input >= qsize); a
\* failed dispatch (the queue was shut down) is jobs_pending-- and -1, and the caller goes to close.
MQueue ==
  /\ mpc = "queue"
  /\ (Count("in") < QSize \/ qShut)
  /\ mb' = mb + 1
  /\ IF qShut
       THEN mwerr' = TRUE /\ mpc' = "flush" /\ UNCHANGED <<q, jp>>
       ELSE /\ q' = Append(q, [b |-> mb, s |-> "in"]) /\ jp' = jp + 1
            /\ mpc' = (IF mb + 1 = NB THEN "flush" ELSE "push") /\ UNCHANGED mwerr
  /\ UNCHANGED <<qShut, cache, addr, bw, baddr, written, eof, mret, xpc, xret>>

\* bgzf_close -> bgzf_flush -> mt_flush_queue: poll until jobs_pending == 0, or the queue is shut down
\* (then -1: bgzf_close_mt and return -1).
MFlush ==
  /\ mpc = "flush"
  /\ (jp = 0 \/ qShut)
  /\ mpc' = IF qShut THEN "fail_mt" ELSE "eof"
  /\ UNCHANGED <<q, qShut, jp, mb, cache, addr, bw, baddr, written, eof, mret, mwerr, xpc, xret>>

\* The EOF block: hwrite + hflush by the caller. On failure: fp->errcode |= BGZF_ERR_IO; return -1
\* (without bgzf_close_mt; Fix: with it).
MEof ==
  /\ mpc = "eof"
  /\ IF FailAt = NB + 1
       THEN (IF Fix THEN mpc' = "fail_mt" /\ UNCHANGED mret ELSE mpc' = "done" /\ mret' = "err")
       ELSE mpc' = "close_mt" /\ UNCHANGED mret
  /\ eof' = (FailAt # NB + 1)
  /\ UNCHANGED <<q, qShut, jp, mb, cache, addr, bw, baddr, written, mwerr, xpc, xret>>

\* bgzf_close_mt -> mt_destroy: destroy the queue, pthread_join the writer; its non-NULL return is an error.
MCloseMt ==
  /\ mpc \in {"close_mt", "fail_mt"}
  /\ Destroy /\ mpc' = IF mpc = "close_mt" THEN "join" ELSE "join_fail"
  /\ UNCHANGED <<jp, mb, cache, addr, bw, baddr, written, eof, mret, mwerr, xpc, xret>>
MJoin ==
  /\ mpc \in {"join", "join_fail"} /\ xpc = "done"
  /\ mret' = IF mpc = "join_fail" \/ xret = "err" THEN "err" ELSE "ok"
  /\ mpc' = "done"
  /\ UNCHANGED <<q, qShut, jp, mb, cache, addr, bw, baddr, written, eof, mwerr, xpc, xret>>

Main == MPush \/ MQueue \/ MFlush \/ MEof \/ MCloseMt \/ MJoin

-----------------------------------------------------------------------------
\* The pool's workers: take the head while there is room, finish in any order.
WTake ==
  /\ ~qShut /\ Count("in") > 0 /\ Count("proc") < NW /\ QSize - Count("done") > Count("proc")
  /\ LET i == CHOOSE i \in 1..Len(q) : q[i].s = "in" /\ \A j \in 1..i-1 : q[j].s # "in"
     IN q' = [q EXCEPT ![i].s = "proc"]
WFinish == \E i \in 1..Len(q) : q[i].s = "proc" /\ q' = [q EXCEPT ![i].s = "done"]
Worker ==
  /\ (WTake \/ WFinish)
  /\ UNCHANGED <<qShut, jp, mb, cache, addr, bw, baddr, written, eof, mpc, mret, mwerr, xpc, xret>>

-----------------------------------------------------------------------------
\* bgzf_mt_writer: next_result_wait (NULL once shut down: the final hflush, destroy, return NULL);
\* bgzf_idx_flush for this block (under idx_m); hwrite (failure: destroy the queue, return -1);
\* block_address += comp_len; jobs_pending--.
XGet ==
  /\ xpc = "get"
  /\ IF qShut
       THEN xpc' = "done" /\ xret' = "null" /\ UNCHANGED <<q, cache, addr, bw, baddr, written, jp>>
       ELSE /\ Len(q) > 0 /\ q[1].s = "done"
            /\ LET b == q[1].b IN
               /\ q' = Tail(q)
               \* bgzf_idx_flush: entries with block_number == block_written get the address reached
               /\ LET k == Len(SelectSeq(cache, LAMBDA e : e = bw)) IN
                    /\ cache' = SubSeq(cache, k + 1, Len(cache))
                    /\ addr' = IF k > 0 THEN [addr EXCEPT ![bw] = baddr] ELSE addr
               /\ bw' = bw + 1
               /\ IF b + 1 = FailAt
                    THEN xpc' = "werr" /\ UNCHANGED <<baddr, written, jp, xret>>
                    ELSE /\ written' = Append(written, b) /\ baddr' = baddr + 1 /\ jp' = jp - 1
                         /\ UNCHANGED <<xpc, xret>>
  /\ UNCHANGED <<qShut, mb, eof, mpc, mret, mwerr>>
XErr ==
  /\ xpc = "werr"
  /\ Destroy /\ xpc' = "done" /\ xret' = "err"
  /\ UNCHANGED <<jp, mb, cache, addr, bw, baddr, written, eof, mpc, mret, mwerr>>

Writer == XGet \/ XErr

Finished == mpc = "done" /\ xpc = "done" /\ UNCHANGED vars
Next == Main \/ Worker \/ Writer \/ Finished
Spec == Init /\ [][Next]_vars /\ WF_vars(Main) /\ WF_vars(Worker) /\ WF_vars(Writer)

-----------------------------------------------------------------------------
\* The file gets the blocks in order, each once.
InOrderOnce == \A i \in 1..Len(written) : written[i] = i - 1

\* A clean close means every block and the EOF block are in the file.
CompleteIfOk == mret = "ok" => (written = [i \in 1..NB |-> i - 1] /\ eof)

\* A failed write is reported: by bgzf_write or by bgzf_close.
ErrorReported == (mpc = "done" /\ FailAt # 0) => (mret = "err" \/ mwerr)

\* Every index entry points at the address its block was written at.
IdxMatch == \A b \in 0..NB-1 : addr[b] # -1 => (addr[b] = b /\ b < Len(written) + 1)

\* When bgzf_close returns, the writer thread has ended (it was joined).
NoLeftoverThread == mpc = "done" => xpc = "done"

Terminates == <>(mpc = "done")
=============================================================================
