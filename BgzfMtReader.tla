---------------------------- MODULE BgzfMtReader ----------------------------
(***************************************************************************)
(* htslib 1.25's multi-threaded BGZF reader (bgzf.c): the reader thread    *)
(* bgzf_mt_reader, the caller's bgzf_read_block, bgzf_check_EOF,           *)
(* bgzf_seek and bgzf_close (mt_destroy), and the out_queue of             *)
(* thread_pool.c that joins them.                                          *)
(*                                                                         *)
(* command_m: every stretch the C runs under command_m without waiting is  *)
(* one action, so two such stretches never interleave. pthread_cond_wait   *)
(* on command_c is modelled as it is: the waiter joins waitC and releases  *)
(* the mutex in the same action; pthread_cond_signal takes one waiter out  *)
(* of waitC (any one), broadcast all of them; a woken thread then runs its *)
(* next stretch, which is when it holds the mutex again. A signal with no  *)
(* waiter is lost, as in pthreads.                                         *)
(*                                                                         *)
(* The thread pool's own condition variables (input_not_full_c,            *)
(* output_avail_c, the workers' pending_c) are taken as awaits on their    *)
(* predicates: next_result_wait polls every 10 s, and dispatch is woken by *)
(* every change it waits for. A worker takes the job at the head of the    *)
(* input while qsize - n_output > n_processing (tpool_worker), and any     *)
(* running job may finish first.                                           *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
  File,       \* blocks: "ok"; "cut" (the block ends early: BGZF_ERR_IO); "gz" (a gzip member that is not BGZF: BGZF_ERR_MT)
  HasMarker,  \* the file ends in the EOF marker block
  Script,     \* the caller's calls in order, then bgzf_close: "eof" (bgzf_check_EOF), "read" (one bgzf_read_block),
              \* "readall" (bgzf_read_block until EOF or error), "seek" (bgzf_seek to the first block)
  QSize,      \* the out_queue's qsize
  Variant,    \* "orig"; "fix2234" (htslib#2234's patch: the error path sets CLOSE); "fixall" (below)
  OOM         \* may pool_alloc and the dispatch's malloc fail?

ASSUME Variant \in {"orig", "fix2234", "fixall"}

\* fixall: every way the reader thread ends tells the caller (CLOSE and a broadcast), bgzf_seek returns -1
\* when it finds CLOSE instead of aborting or waiting, the BGZF_ERR_MT path returns NULL so the caller's
\* fallback to reading without threads goes ahead, and a failed allocation returns non-NULL so it is an
\* error rather than that fallback from where the reader had got to.
Fix2234 == Variant \in {"fix2234", "fixall"}
FixAll  == Variant = "fixall"

VARIABLES
  rpc,    \* reader thread
  rpos,   \* the hFILE's position, as a block index (shared: the caller's single-threaded fallback reads on from it)
  rjob,   \* the job the reader is dispatching: [k |-> "data" | "eof" | "err" | "mt", b |-> block]
  rret,   \* what bgzf_mt_reader returned: "none" (running), "null", "err" (&j->errcode)
  mpc,    \* the caller (main thread)
  mi,     \* index into Script
  mk,     \* where mt_destroy returns to: "read", "readall", "close"
  mres,   \* the last bgzf_read_block result: "none", "data", "eof", "err"
  mhit,   \* fp->mt->hit_eof
  mErr,   \* fp->errcode != 0 (sticky)
  mt,     \* fp->mt is set
  del,    \* the blocks bgzf_read_block returned since the last seek
  cmd,    \* mt->command
  waitC,  \* threads in pthread_cond_wait on command_c: subset of {"m", "r"}
  q,      \* out_queue in serial order: <<[k, b, s]>>, s = "in" (queued), "proc" (on a worker), "done" (a result)
  qShut,  \* q->shutdown
  qNoMore,\* q->no_more_input
  qWake   \* q->wake_dispatch

rvars == <<rpc, rpos, rjob, rret>>
mvars == <<mpc, mi, mk, mres, mhit, mErr, mt, del>>
qvars == <<q, qShut, qNoMore, qWake>>
vars  == <<rpc, rpos, rjob, rret, mpc, mi, mk, mres, mhit, mErr, mt, del, cmd, waitC, q, qShut, qNoMore, qWake>>

Init ==
  /\ rpc = "restart" /\ rpos = 1 /\ rjob = [k |-> "none", b |-> 0] /\ rret = "none"
  /\ mpc = "next" /\ mi = 1 /\ mk = "close" /\ mres = "none" /\ mhit = FALSE /\ mErr = FALSE /\ mt = TRUE /\ del = <<>>
  /\ cmd = "NONE" /\ waitC = {}
  /\ q = <<>> /\ qShut = FALSE /\ qNoMore = FALSE /\ qWake = FALSE

-----------------------------------------------------------------------------
\* pthread_cond_signal / broadcast on command_c; SignalThenWait: signal, then wait in the same stretch.
SignalOne == IF waitC = {} THEN UNCHANGED waitC ELSE \E w \in waitC : waitC' = waitC \ {w}
Broadcast == waitC' = {}
SignalThenWait(t) == IF waitC = {} THEN waitC' = {t} ELSE \E w \in waitC : waitC' = (waitC \ {w}) \cup {t}

\* hts_tpool_process_destroy: no_more_input, reset (drops queued jobs and results, waits for running ones), shutdown.
Destroy == q' = <<>> /\ qShut' = TRUE /\ qNoMore' = TRUE

Count(st) == Cardinality({i \in 1..Len(q) : q[i].s = st})
DoneCount == Count("done")
InCount   == Count("in")
ProcCount == Count("proc")

\* hts_tpool_dispatch3(..., nonblock = 0): its wait loop has ended / it then queues the job.
DispatchFree == ~((qNoMore \/ InCount >= QSize) /\ ~qShut /\ ~qWake)
DispatchOK   == ~qNoMore /\ ~qShut
Enqueue      == q' = Append(q, [k |-> rjob.k, b |-> rjob.b, s |-> "in"]) /\ qWake' = FALSE /\ UNCHANGED <<qShut, qNoMore>>

RDone(r) == rpc' = "done" /\ rret' = r

\* bgzf_mt_seek, under command_m: hts_tpool_process_reset, hseek, SEEK_DONE and a signal.
RSeek == q' = <<>> /\ rpos' = 1 /\ cmd' = "SEEK_DONE" /\ SignalOne /\ rpc' = "restart"
         /\ UNCHANGED <<rjob, rret, qShut, qNoMore, qWake>>
\* bgzf_mt_eof: the EOF check, HAS_EOF_DONE and a signal.
REof(next) == cmd' = "HAS_EOF_DONE" /\ SignalOne /\ rpc' = next /\ UNCHANGED <<rpos, rjob, rret>> /\ UNCHANGED qvars

\* How a reader that ends on its own leaves: fixall says so with CLOSE and a broadcast.
OomRet == IF FixAll THEN "err" ELSE "null"
RGone == IF FixAll THEN cmd' = "CLOSE" /\ Broadcast ELSE UNCHANGED <<cmd, waitC>>

-----------------------------------------------------------------------------
\* bgzf_mt_reader

\* restart: pool_alloc of the first job (if (!j) goto err).
RRestart ==
  /\ rpc = "restart"
  /\ \/ rpc' = "read"
     \/ OOM /\ rpc' = "erroom"
  /\ UNCHANGED <<rpos, rjob, rret, cmd, waitC>> /\ UNCHANGED qvars /\ UNCHANGED mvars

\* bgzf_mt_read_block
RRead ==
  /\ rpc = "read"
  /\ IF rpos > Len(File)
       THEN rjob' = [k |-> "eof", b |-> 0] /\ rpc' = "nul" /\ UNCHANGED rpos            \* count == 0
       ELSE CASE File[rpos] = "ok"  -> rjob' = [k |-> "data", b |-> rpos] /\ rpos' = rpos + 1 /\ rpc' = "dispatch"
              [] File[rpos] = "cut" -> rjob' = [k |-> "err", b |-> 0] /\ rpos' = Len(File) + 1 /\ rpc' = "nul"
              [] File[rpos] = "gz"  -> rjob' = [k |-> "mt", b |-> 0] /\ rpc' = "nul" /\ UNCHANGED rpos  \* hpeek only
  /\ UNCHANGED <<rret, cmd, waitC>> /\ UNCHANGED qvars /\ UNCHANGED mvars

\* while (read_block == 0) { dispatch3(decode) ... }: a failed dispatch is job_cleanup; goto err.
RDispatch ==
  /\ rpc = "dispatch" /\ DispatchFree
  /\ IF DispatchOK
       THEN \/ Enqueue /\ rpc' = "cmd"
            \/ OOM /\ rpc' = "erroom" /\ UNCHANGED qvars
       ELSE rpc' = "err" /\ UNCHANGED qvars
  /\ UNCHANGED <<rpos, rjob, rret, cmd, waitC>> /\ UNCHANGED mvars

\* The loop's command check, under command_m.
RCmd ==
  /\ rpc = "cmd"
  /\ CASE cmd = "SEEK"    -> RSeek
       [] cmd = "HAS_EOF" -> REof("alloc")
       [] cmd \in {"SEEK_DONE", "HAS_EOF_DONE"} -> SignalOne /\ rpc' = "alloc" /\ UNCHANGED <<rpos, rjob, rret, cmd>> /\ UNCHANGED qvars
       [] cmd = "CLOSE"   -> SignalOne /\ Destroy /\ RDone("null") /\ UNCHANGED <<rpos, rjob, cmd, qWake>>
       [] OTHER           -> rpc' = "alloc" /\ UNCHANGED <<rpos, rjob, rret, cmd, waitC>> /\ UNCHANGED qvars
  /\ UNCHANGED mvars

\* pool_alloc of the next job: if (!j) { destroy; return NULL; }  (no CLOSE)
RAlloc ==
  /\ rpc = "alloc"
  /\ \/ rpc' = "read" /\ UNCHANGED <<rpos, rjob, rret, cmd, waitC>> /\ UNCHANGED qvars
     \/ OOM /\ Destroy /\ RDone(OomRet) /\ RGone /\ UNCHANGED <<rpos, rjob, qWake>>
  /\ UNCHANGED mvars

\* After the loop: dispatch3(bgzf_nul_func) of the EOF job, the error job (hit_eof, errcode set) or the
\* BGZF_ERR_MT job. A failed dispatch: job_cleanup; destroy; return NULL.
RNul ==
  /\ rpc = "nul" /\ DispatchFree
  /\ IF DispatchOK
       THEN \/ /\ Enqueue
               /\ rpc' = CASE rjob.k = "eof" -> "wait"
                           [] rjob.k = "err" -> "errdestroy"
                           [] rjob.k = "mt"  -> "mtret"
               /\ UNCHANGED <<rpos, rjob, rret, cmd, waitC>>
            \/ OOM /\ Destroy /\ RDone(OomRet) /\ RGone /\ UNCHANGED <<rpos, rjob, qWake>>
       ELSE Destroy /\ RDone("null") /\ RGone /\ UNCHANGED <<rpos, rjob, qWake>>
  /\ UNCHANGED mvars

\* if (j->errcode != 0) { destroy; return &j->errcode; }  (htslib#2234's patch then sets CLOSE and broadcasts)
RErrDestroy ==
  /\ rpc = "errdestroy"
  /\ Destroy /\ UNCHANGED qWake
  /\ IF Fix2234 THEN rpc' = "errclose" /\ UNCHANGED rret ELSE RDone("err")
  /\ UNCHANGED <<rpos, rjob, cmd, waitC>> /\ UNCHANGED mvars
RErrClose ==
  /\ rpc = "errclose"
  /\ cmd' = "CLOSE" /\ Broadcast /\ RDone("err")
  /\ UNCHANGED <<rpos, rjob>> /\ UNCHANGED qvars /\ UNCHANGED mvars

\* BGZF_ERR_MT: ref_decr; return &j->errcode.
RMtRet ==
  /\ rpc = "mtret"
  /\ IF FixAll THEN cmd' = "CLOSE" /\ Broadcast /\ RDone("null")
               ELSE RDone("err") /\ UNCHANGED <<cmd, waitC>>
  /\ UNCHANGED <<rpos, rjob>> /\ UNCHANGED qvars /\ UNCHANGED mvars

\* At EOF: for (;;) { lock; if (command == NONE) cond_wait; switch ... }
RSwitch(after) ==
  CASE cmd = "SEEK"    -> RSeek
    [] cmd = "HAS_EOF" -> REof("wait")
    [] cmd \in {"SEEK_DONE", "HAS_EOF_DONE"} -> SignalOne /\ rpc' = "wait" /\ UNCHANGED <<rpos, rjob, rret, cmd>> /\ UNCHANGED qvars
    [] cmd = "CLOSE"   -> SignalOne /\ Destroy /\ RDone("null") /\ UNCHANGED <<rpos, rjob, cmd, qWake>>
    [] OTHER           -> rpc' = "wait" /\ UNCHANGED <<rpos, rjob, rret, cmd>> /\ UNCHANGED qvars /\ after

RWait ==
  /\ rpc = "wait"
  /\ IF cmd = "NONE"
       THEN waitC' = waitC \cup {"r"} /\ rpc' = "rwaiting" /\ UNCHANGED <<rpos, rjob, rret, cmd>> /\ UNCHANGED qvars
       ELSE RSwitch(UNCHANGED waitC)
  /\ UNCHANGED mvars
RWoken ==
  /\ rpc = "rwaiting" /\ "r" \notin waitC
  /\ RSwitch(UNCHANGED waitC)
  /\ UNCHANGED mvars

\* err: lock; command = CLOSE; signal; unlock; destroy; return NULL.
RErr ==
  /\ rpc = "err"
  /\ cmd' = "CLOSE" /\ SignalOne /\ Destroy /\ RDone("null")
  /\ UNCHANGED <<rpos, rjob, qWake>> /\ UNCHANGED mvars

\* The same, after an allocation failed (OOM): fixall returns non-NULL, so mt_destroy reports it.
RErrOom ==
  /\ rpc = "erroom"
  /\ cmd' = "CLOSE" /\ SignalOne /\ Destroy /\ RDone(OomRet)
  /\ UNCHANGED <<rpos, rjob, qWake>> /\ UNCHANGED mvars

Reader == RErrOom \/ RRestart \/ RRead \/ RDispatch \/ RCmd \/ RAlloc \/ RNul \/ RErrDestroy \/ RErrClose \/ RMtRet
          \/ RWait \/ RWoken \/ RErr

-----------------------------------------------------------------------------
\* The decode workers: take the input's head while there is room for every running job's result, and
\* finish running jobs in any order.
WTake ==
  /\ ~qShut /\ InCount > 0 /\ QSize - DoneCount > ProcCount
  /\ LET i == CHOOSE i \in 1..Len(q) : q[i].s = "in" /\ \A j \in 1..i-1 : q[j].s # "in"
     IN q' = [q EXCEPT ![i].s = "proc"]
WFinish ==
  /\ \E i \in 1..Len(q) : q[i].s = "proc" /\ q' = [q EXCEPT ![i].s = "done"]
Worker ==
  /\ (WTake \/ WFinish)
  /\ UNCHANGED <<qShut, qNoMore, qWake, cmd, waitC>> /\ UNCHANGED rvars /\ UNCHANGED mvars

-----------------------------------------------------------------------------
\* The caller

Advance == mi' = mi + 1 /\ mpc' = "next"
\* bgzf_read_block returned res; "readall" goes on after a block.
ReadDone(res) == mres' = res /\ IF mpc = "readall" /\ res = "data" THEN UNCHANGED <<mpc, mi>> ELSE Advance

MNext ==
  /\ mpc = "next"
  /\ mpc' = IF mi > Len(Script) THEN "close" ELSE Script[mi]
  /\ UNCHANGED <<mi, mk, mres, mhit, mErr, mt, del, cmd, waitC>> /\ UNCHANGED rvars /\ UNCHANGED qvars

\* bgzf_check_EOF
MEof ==
  /\ mpc = "eof"
  /\ IF ~mt
       THEN Advance /\ UNCHANGED <<cmd, waitC, qWake>>     \* bgzf_check_EOF_common on the hFILE
       ELSE LET c == IF cmd # "CLOSE" THEN "HAS_EOF" ELSE cmd IN
            /\ cmd' = c /\ qWake' = TRUE
            /\ IF c = "CLOSE" THEN SignalOne /\ Advance                     \* "possible error in bgzf_mt_reader"
                              ELSE SignalThenWait("m") /\ mpc' = "eofwait" /\ UNCHANGED mi
  /\ UNCHANGED <<mk, mres, mhit, mErr, mt, del, q, qShut, qNoMore>> /\ UNCHANGED rvars
MEofWoken ==
  /\ mpc = "eofwait" /\ "m" \notin waitC
  /\ CASE cmd = "HAS_EOF_DONE" -> cmd' = "NONE" /\ Advance /\ UNCHANGED waitC
       [] cmd = "HAS_EOF"      -> SignalThenWait("m") /\ UNCHANGED <<cmd, mpc, mi>>   \* resend, loop, wait
       [] cmd = "CLOSE"        -> Advance /\ UNCHANGED <<cmd, waitC>>
       [] OTHER                -> mpc' = "abort" /\ UNCHANGED <<cmd, waitC, mi>>
  /\ UNCHANGED <<mk, mres, mhit, mErr, mt, del>> /\ UNCHANGED rvars /\ UNCHANGED qvars

\* bgzf_seek_common
MSeek ==
  /\ mpc = "seek"
  /\ IF ~mt
       THEN rpos' = 1 /\ del' = <<>> /\ Advance /\ UNCHANGED <<cmd, waitC, qWake, mhit, mErr>>
       ELSE IF FixAll /\ cmd = "CLOSE"
         THEN mErr' = TRUE /\ Advance /\ UNCHANGED <<rpos, del, cmd, waitC, qWake, mhit>>
         ELSE /\ mhit' = FALSE /\ cmd' = "SEEK" /\ qWake' = TRUE
              /\ SignalThenWait("m") /\ mpc' = "seekwait"
              /\ UNCHANGED <<rpos, del, mErr, mi>>
  /\ UNCHANGED <<rpc, rjob, rret, mk, mres, mt, q, qShut, qNoMore>>
MSeekWoken ==
  /\ mpc = "seekwait" /\ "m" \notin waitC
  /\ CASE cmd = "SEEK_DONE"         -> cmd' = "NONE" /\ del' = <<>> /\ mres' = "none" /\ Advance /\ UNCHANGED <<waitC, mErr>>
       [] cmd = "SEEK"              -> SignalThenWait("m") /\ UNCHANGED <<cmd, del, mres, mpc, mi, mErr>>
       [] FixAll /\ cmd = "CLOSE"   -> mErr' = TRUE /\ Advance /\ UNCHANGED <<cmd, waitC, del, mres>>
       [] OTHER                     -> mpc' = "abort" /\ UNCHANGED <<cmd, waitC, del, mres, mi, mErr>>
  /\ UNCHANGED <<mk, mhit, mt>> /\ UNCHANGED rvars /\ UNCHANGED qvars

\* bgzf_read_block once fp->mt is gone: read on from the hFILE's position.
SerialRead ==
  IF rpos > Len(File) THEN ReadDone("eof") /\ UNCHANGED <<rpos, del, mErr>>
  ELSE IF File[rpos] = "cut" THEN mErr' = TRUE /\ rpos' = Len(File) + 1 /\ ReadDone("err") /\ UNCHANGED del
  ELSE del' = Append(del, rpos) /\ rpos' = rpos + 1 /\ ReadDone("data") /\ UNCHANGED mErr

\* mt_destroy, first part: lock; CLOSE; signal; wake_dispatch; unlock.
MtDestroy1(k) == cmd' = "CLOSE" /\ SignalOne /\ qWake' = TRUE /\ mpc' = "mtd2" /\ mk' = k

\* bgzf_read_block with fp->mt
MRead ==
  /\ mpc \in {"read", "readall"}
  /\ IF mErr THEN ReadDone("err") /\ UNCHANGED <<rpos, mk, mhit, mErr, mt, del, cmd, waitC>> /\ UNCHANGED qvars
     ELSE IF ~mt THEN SerialRead /\ UNCHANGED <<mk, mhit, mt, cmd, waitC>> /\ UNCHANGED qvars
     ELSE IF mhit THEN ReadDone("eof") /\ UNCHANGED <<rpos, mk, mhit, mErr, mt, del, cmd, waitC>> /\ UNCHANGED qvars
     ELSE IF qShut                                             \* next_result_wait returns NULL: !j
       THEN MtDestroy1(mpc) /\ UNCHANGED <<rpos, mi, mres, mhit, mErr, mt, del, q, qShut, qNoMore>>
     ELSE /\ Len(q) > 0 /\ q[1].s = "done"                     \* next_result_wait
          /\ q' = Tail(q) /\ UNCHANGED <<qShut, qNoMore, rpos>>
          /\ CASE q[1].k = "data" -> del' = Append(del, q[1].b) /\ ReadDone("data") /\ UNCHANGED <<mk, mhit, mErr, mt, cmd, waitC, qWake>>
               [] q[1].k = "eof"  -> mhit' = TRUE /\ ReadDone("eof") /\ UNCHANGED <<mk, mErr, mt, del, cmd, waitC, qWake>>
               [] q[1].k = "err"  -> mErr' = TRUE /\ ReadDone("err") /\ UNCHANGED <<mk, mhit, mt, del, cmd, waitC, qWake>>
               [] q[1].k = "mt"   -> MtDestroy1(mpc) /\ UNCHANGED <<mi, mres, mhit, mErr, mt, del>>
  /\ UNCHANGED <<rpc, rjob, rret>>

\* bgzf_close -> mt_destroy
MClose ==
  /\ mpc = "close"
  /\ IF ~mt THEN mpc' = "done" /\ UNCHANGED <<mk, cmd, waitC, qWake>>
            ELSE MtDestroy1("close")
  /\ UNCHANGED <<mi, mres, mhit, mErr, mt, del, q, qShut, qNoMore>> /\ UNCHANGED rvars

\* mt_destroy, second part: hts_tpool_process_destroy.
MtDestroy2 ==
  /\ mpc = "mtd2"
  /\ Destroy /\ mpc' = "join"
  /\ UNCHANGED <<mi, mk, mres, mhit, mErr, mt, del, cmd, waitC, qWake>> /\ UNCHANGED rvars

\* pthread_join; a non-NULL return makes mt_destroy return -1 (fp->errcode = BGZF_ERR_IO), else the
\* caller reads on without threads.
MJoin ==
  /\ mpc = "join" /\ rpc = "done"
  /\ IF mk = "close" THEN mpc' = "done" /\ UNCHANGED <<mi, mres, mErr, mt>>
     ELSE IF rret # "null"
       THEN mErr' = TRUE /\ mres' = "err" /\ Advance /\ UNCHANGED mt
       ELSE mt' = FALSE /\ mpc' = mk /\ UNCHANGED <<mi, mres, mErr>>
  /\ UNCHANGED <<mk, mhit, del, cmd, waitC>> /\ UNCHANGED rvars /\ UNCHANGED qvars

Main == MNext \/ MEof \/ MEofWoken \/ MSeek \/ MSeekWoken \/ MRead \/ MClose \/ MtDestroy2 \/ MJoin

Finished == mpc = "done" /\ rpc = "done" /\ UNCHANGED vars

Next == Reader \/ Worker \/ Main \/ Finished

Spec == Init /\ [][Next]_vars /\ WF_vars(Reader) /\ WF_vars(Worker) /\ WF_vars(Main)

-----------------------------------------------------------------------------
\* Properties

\* The caller never reaches an abort() for an unexpected command.
NoAbort == mpc # "abort"

\* Blocks come back once each, in order, from the first block after the last seek.
InOrder == \A i \in 1..Len(del) : del[i] = i

\* EOF only after every block was returned and only on a file that has no cut block.
NoSilentLoss == mres = "eof" => (Len(del) = Len(File) /\ \A i \in 1..Len(File) : File[i] # "cut")

\* A read fails only on a file that has a cut block.
NoFalseError == mres = "err" => \E i \in 1..Len(File) : File[i] = "cut"

\* Every call returns and bgzf_close finishes (TLC reports a hang where nothing can move as a deadlock).
Terminates == <>(mpc = "done")
=============================================================================
