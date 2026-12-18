----------------------------- MODULE PoolShared -----------------------------
(***************************************************************************)
(* htslib 1.25's hts_tpool (thread_pool.c) at the level of single signals, *)
(* with two process queues on one pool, as samtools' -@ sets it up         *)
(* (sam_view.c: hts_tpool_init, then HTS_OPT_THREAD_POOL on the input and  *)
(* the output, qsize 0, so bgzf_thread_pool makes each queue's qsize       *)
(* 2 * threads):                                                           *)
(*   - "in": the BGZF reader thread (bgzf_mt_reader) dispatches decode     *)
(*     jobs; the main thread takes the results (bgzf_read_block ->         *)
(*     hts_tpool_next_result_wait);                                        *)
(*   - "out": the main thread dispatches encode jobs (mt_queue); the       *)
(*     writer thread (bgzf_mt_writer) takes the results; at the end the    *)
(*     main thread waits until the writer has written them all             *)
(*     (mt_flush_queue's jobs_pending loop).                               *)
(*                                                                         *)
(* Every stretch the C runs under pool_m without waiting is one action.    *)
(* Each condition variable is modelled with its waiters: a signal wakes    *)
(* one waiter (or none: then it is lost), a broadcast all of them; a woken *)
(* thread runs its next stretch, which is when it holds pool_m again.      *)
(*   - workers: pending_c, one per worker, signalled only by               *)
(*     wake_next_worker (t_stack_top, the lowest waiting index) and        *)
(*     hts_tpool_process_flush (not used here). A worker counts in         *)
(*     nwaiting and t_stack from its wait until it runs again, so a second *)
(*     signal to a worker that was signalled but has not run yet is lost.  *)
(*   - input_not_full_c (one per queue; its one waiter is the queue's      *)
(*     dispatcher): broadcast by tpool_worker when n_input drops from      *)
(*     >= qsize, signalled by next_result_locked when n_output and n_input *)
(*     are both under qsize.                                               *)
(*   - output_avail_c (one per queue; its waiter is the consumer):         *)
(*     broadcast by hts_tpool_add_result when the result is next_serial.   *)
(*     hts_tpool_next_result_wait waits with a 10 s timeout: the Timeout   *)
(*     action, off when Timeouts = FALSE, so that a state where only a     *)
(*     timeout could go on shows as a deadlock.                            *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
  NW,        \* pool threads
  NJobs,     \* blocks read (and so written)
  QSize,     \* each queue's qsize
  Timeouts,  \* may a 10 s timedwait in next_result_wait end without a broadcast?
  WakeFix    \* wake_next_worker also signals a waiting worker that has not been signalled yet
             \* (the next lowest index), instead of only t_stack_top

Q == {"in", "out"}
Wk == 1..NW
Other(q) == IF q = "in" THEN "out" ELSE "in"

VARIABLES
  qin,      \* [q -> <<serial ...>>] queued input
  qdone,    \* [q -> SUBSET serials] results waiting to be taken
  curr,     \* [q -> serial] next serial to hand out (dispatch)
  nxt,      \* [q -> serial] next serial to take (next_serial)
  qhead,    \* p->q_head
  wpc,      \* [w -> "scan" | "wait" | "run" | "relock"]
  wq, wj,   \* [w -> queue], [w -> serial]: the job a worker runs
  waitW,    \* workers in pthread_cond_wait(pending_c), or signalled and not yet run (t_stack[w] == 1)
  sigW,     \* the waiting workers that have been signalled
  infW,     \* [q -> SUBSET {"R","M"}]: waiters on input_not_full_c
  oaW,      \* [q -> SUBSET {"M","X"}]: waiters on output_avail_c
  rpc, rk,  \* reader thread: pc, decode jobs dispatched
  mpc, mk,  \* main thread: pc, blocks taken (each is then dispatched for encoding)
  xpc, xk,  \* writer thread: pc, blocks written
  lost      \* history: a wake_next_worker signal went to a worker already signalled

vars == <<qin, qdone, curr, nxt, qhead, wpc, wq, wj, waitW, sigW, infW, oaW, rpc, rk, mpc, mk, xpc, xk, lost>>

Init ==
  /\ qin = [q \in Q |-> <<>>] /\ qdone = [q \in Q |-> {}]
  /\ curr = [q \in Q |-> 0] /\ nxt = [q \in Q |-> 0] /\ qhead = "in"
  /\ wpc = [w \in Wk |-> "scan"] /\ wq = [w \in Wk |-> "in"] /\ wj = [w \in Wk |-> 0]
  /\ waitW = {} /\ sigW = {}
  /\ infW = [q \in Q |-> {}] /\ oaW = [q \in Q |-> {}]
  /\ rpc = "disp" /\ rk = 0 /\ mpc = "get" /\ mk = 0 /\ xpc = "get" /\ xk = 0 /\ lost = FALSE

NIn(q)   == Len(qin[q])
NProc(q) == Cardinality({w \in Wk : wpc[w] \in {"run"} /\ wq[w] = q})
NOut(q)  == Cardinality(qdone[q])
NJobsAll == NIn("in") + NIn("out")
NWaiting == Cardinality(waitW)
Room(q)  == QSize - NOut(q) > NProc(q)
Takeable(q) == NIn(q) > 0 /\ Room(q)
Top == IF waitW = {} THEN 0 ELSE CHOOSE w \in waitW : \A v \in waitW : w <= v

\* wake_next_worker(q), under pool_m: q_head = q; signal t_stack_top if
\* t_stack_top >= 0 && njobs > tsize - nwaiting && n_processing < qsize - n_output.
\* (Its arguments are the values after the caller's own changes in the same stretch.)
WakeNext(q, njobs, room) ==
  LET sig == waitW # {} /\ njobs > NW - NWaiting /\ room
      cand == IF WakeFix /\ (waitW \ sigW) # {}
                THEN CHOOSE w \in waitW \ sigW : \A v \in waitW \ sigW : w <= v
                ELSE Top
  IN /\ qhead' = q
     /\ IF sig
          THEN /\ sigW' = sigW \cup {cand}
               /\ lost' = (lost \/ cand \in sigW)
          ELSE UNCHANGED <<sigW, lost>>

-----------------------------------------------------------------------------
\* tpool_worker

\* The outer loop's scan from q_head for a queue with input and room, then the inner loop's first take; or
\* the wait on pending_c. Used where the worker holds pool_m at the top of the outer loop.
TakeFrom(w, q) ==
  /\ wpc' = [wpc EXCEPT ![w] = "run"] /\ wq' = [wq EXCEPT ![w] = q] /\ wj' = [wj EXCEPT ![w] = Head(qin[q])]
  /\ qin' = [qin EXCEPT ![q] = Tail(qin[q])]
  \* if (q->n_input-- >= q->qsize) broadcast(input_not_full_c)
  /\ infW' = IF NIn(q) >= QSize THEN [infW EXCEPT ![q] = {}] ELSE infW
ScanOrWait(w) ==
  IF Takeable(qhead) THEN TakeFrom(w, qhead) /\ UNCHANGED <<waitW, qhead>>
  ELSE IF Takeable(Other(qhead)) THEN TakeFrom(w, Other(qhead)) /\ UNCHANGED <<waitW, qhead>>
  ELSE /\ wpc' = [wpc EXCEPT ![w] = "wait"] /\ waitW' = waitW \cup {w}
       /\ UNCHANGED <<qin, infW, wq, wj, qhead>>

WScan(w) ==
  /\ wpc[w] = "scan"
  /\ ScanOrWait(w)
  /\ UNCHANGED <<qdone, curr, nxt, sigW, oaW, rpc, rk, mpc, mk, xpc, xk, lost>>

\* Woken: t_stack[w] = 0, nwaiting--, continue: the scan again, in the same stretch.
WWoken(w) ==
  /\ wpc[w] = "wait" /\ w \in sigW
  /\ sigW' = sigW \ {w}
  /\ LET wt == waitW \ {w} IN
       IF Takeable(qhead) THEN TakeFrom(w, qhead) /\ waitW' = wt /\ UNCHANGED qhead
       ELSE IF Takeable(Other(qhead)) THEN TakeFrom(w, Other(qhead)) /\ waitW' = wt /\ UNCHANGED qhead
       ELSE wpc' = [wpc EXCEPT ![w] = "wait"] /\ waitW' = waitW /\ UNCHANGED <<qin, infW, wq, wj, qhead>>
  /\ UNCHANGED <<qdone, curr, nxt, oaW, rpc, rk, mpc, mk, xpc, xk, lost>>

\* hts_tpool_add_result: n_processing--, the result appended, broadcast(output_avail_c) if it is next_serial.
WFinish(w) ==
  /\ wpc[w] = "run"
  /\ LET q == wq[w] IN
       /\ qdone' = [qdone EXCEPT ![q] = @ \cup {wj[w]}]
       /\ oaW' = IF wj[w] = nxt[q] THEN [oaW EXCEPT ![q] = {}] ELSE oaW
  /\ wpc' = [wpc EXCEPT ![w] = "relock"]
  /\ UNCHANGED <<qin, curr, nxt, qhead, wq, wj, waitW, sigW, infW, rpc, rk, mpc, mk, xpc, xk, lost>>

\* Back under pool_m: the inner loop goes on with the same queue while it has input and room; else
\* q_head = q_head->next and the outer loop scans again, all in this stretch.
WRelock(w) ==
  /\ wpc[w] = "relock"
  /\ LET q == wq[w] IN
       IF Takeable(q) THEN TakeFrom(w, q) /\ UNCHANGED <<waitW, qhead>>
       ELSE LET h == Other(qhead) IN
            IF Takeable(h) THEN TakeFrom(w, h) /\ qhead' = h /\ UNCHANGED waitW
            ELSE IF Takeable(Other(h)) THEN TakeFrom(w, Other(h)) /\ qhead' = h /\ UNCHANGED waitW
            ELSE /\ wpc' = [wpc EXCEPT ![w] = "wait"] /\ waitW' = waitW \cup {w} /\ qhead' = h
                 /\ UNCHANGED <<qin, infW, wq, wj>>
  /\ UNCHANGED <<qdone, curr, nxt, sigW, oaW, rpc, rk, mpc, mk, xpc, xk, lost>>

Worker == \E w \in Wk : WScan(w) \/ WWoken(w) \/ WFinish(w) \/ WRelock(w)

-----------------------------------------------------------------------------
\* hts_tpool_dispatch3(nonblock = 0): it waits on input_not_full_c while n_input >= qsize.
DispatchBlocked(q) == NIn(q) >= QSize

\* hts_tpool_next_result_wait by thread t on queue q: take next_serial if it is there (then, with
\* n_output < qsize: signal(input_not_full_c) if n_input < qsize, and wake_next_worker(q)); else wait on
\* output_avail_c (10 s).
Take(t, q) ==
  /\ qdone' = [qdone EXCEPT ![q] = @ \ {nxt[q]}] /\ nxt' = [nxt EXCEPT ![q] = @ + 1]
  /\ IF NOut(q) - 1 < QSize
       THEN /\ infW' = IF NIn(q) < QSize /\ infW[q] # {} THEN [infW EXCEPT ![q] = {}] ELSE infW
            /\ WakeNext(q, NJobsAll, QSize - (NOut(q) - 1) > NProc(q))
       ELSE UNCHANGED <<infW, qhead, sigW, lost>>

\* The reader thread: NJobs decode jobs, then it stops (its EOF job is one of them).
RDisp ==
  /\ rpc \in {"disp", "dwait"} /\ "R" \notin infW["in"]
  /\ IF DispatchBlocked("in")
       THEN infW' = [infW EXCEPT !["in"] = @ \cup {"R"}] /\ rpc' = "dwait"
            /\ UNCHANGED <<qin, curr, qhead, sigW, lost, rk>>
       ELSE /\ qin' = [qin EXCEPT !["in"] = Append(@, curr["in"])] /\ curr' = [curr EXCEPT !["in"] = @ + 1]
            /\ WakeNext("in", NJobsAll + 1, QSize - NOut("in") > NProc("in"))
            /\ rk' = rk + 1 /\ rpc' = IF rk + 1 = NJobs THEN "done" ELSE "disp"
            /\ UNCHANGED infW
  /\ UNCHANGED <<qdone, nxt, wpc, wq, wj, waitW, oaW, mpc, mk, xpc, xk>>

\* The main thread: take a decoded block (bgzf_read_block), dispatch its encode job (mt_queue).
MGet ==
  /\ mpc \in {"get", "gwait"} /\ "M" \notin oaW["in"]
  /\ IF nxt["in"] \in qdone["in"]
       THEN Take("M", "in") /\ mpc' = "put" /\ UNCHANGED oaW
       ELSE oaW' = [oaW EXCEPT !["in"] = @ \cup {"M"}] /\ mpc' = "gwait"
            /\ UNCHANGED <<qdone, nxt, infW, qhead, sigW, lost>>
  /\ UNCHANGED <<qin, curr, wpc, wq, wj, waitW, rpc, rk, mk, xpc, xk>>
MPut ==
  /\ mpc \in {"put", "pwait"} /\ "M" \notin infW["out"]
  /\ IF DispatchBlocked("out")
       THEN infW' = [infW EXCEPT !["out"] = @ \cup {"M"}] /\ mpc' = "pwait"
            /\ UNCHANGED <<qin, curr, qhead, sigW, lost, mk>>
       ELSE /\ qin' = [qin EXCEPT !["out"] = Append(@, curr["out"])] /\ curr' = [curr EXCEPT !["out"] = @ + 1]
            /\ WakeNext("out", NJobsAll + 1, QSize - NOut("out") > NProc("out"))
            /\ mk' = mk + 1 /\ mpc' = IF mk + 1 = NJobs THEN "flush" ELSE "get"
            /\ UNCHANGED infW
  /\ UNCHANGED <<qdone, nxt, wpc, wq, wj, waitW, oaW, rpc, rk, xpc, xk>>
\* mt_flush_queue: polls (10 ms) until the writer has written every block.
MFlush ==
  /\ mpc = "flush" /\ xk = NJobs
  /\ mpc' = "done"
  /\ UNCHANGED <<qin, qdone, curr, nxt, qhead, wpc, wq, wj, waitW, sigW, infW, oaW, rpc, rk, mk, xpc, xk, lost>>

\* The writer thread (bgzf_mt_writer): take each encoded block in order and write it.
XGet ==
  /\ xpc \in {"get", "gwait"} /\ "X" \notin oaW["out"]
  /\ IF nxt["out"] \in qdone["out"]
       THEN Take("X", "out") /\ xk' = xk + 1 /\ xpc' = (IF xk + 1 = NJobs THEN "done" ELSE "get") /\ UNCHANGED oaW
       ELSE oaW' = [oaW EXCEPT !["out"] = @ \cup {"X"}] /\ xpc' = "gwait"
            /\ UNCHANGED <<qdone, nxt, infW, qhead, sigW, lost, xk>>
  /\ UNCHANGED <<qin, curr, wpc, wq, wj, waitW, rpc, rk, mpc, mk>>

\* The 10 s timedwait in next_result_wait ends.
Timeout ==
  /\ Timeouts
  /\ \E q \in Q : oaW[q] # {} /\ oaW' = [oaW EXCEPT ![q] = {}]
  /\ UNCHANGED <<qin, qdone, curr, nxt, qhead, wpc, wq, wj, waitW, sigW, infW, rpc, rk, mpc, mk, xpc, xk, lost>>

Finished == mpc = "done" /\ xpc = "done" /\ rpc = "done" /\ UNCHANGED vars

Threads == RDisp \/ MGet \/ MPut \/ MFlush \/ XGet
Next == Worker \/ Threads \/ Timeout \/ Finished
Spec == Init /\ [][Next]_vars /\ WF_vars(Worker) /\ WF_vars(Threads) /\ WF_vars(Timeout)

-----------------------------------------------------------------------------
AllDone == mpc = "done" /\ xpc = "done" /\ rpc = "done"
Terminates == <>AllDone

\* A worker sleeps while a queue has work it could take, and every other worker is asleep too
\* (nothing is running: the work waits for an event that may not come).
NoIdlePool == ~(\A w \in Wk : wpc[w] = "wait" /\ w \notin sigW) \/ ~(Takeable("in") \/ Takeable("out"))

\* No wake_next_worker signal lands on a worker that was already signalled.
NoLostSignal == ~lost
=============================================================================
