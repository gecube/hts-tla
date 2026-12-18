----------------------------- MODULE SamMtRead -----------------------------
(***************************************************************************)
(* htslib 1.25's threaded SAM reader (sam.c): sam_dispatcher_read cuts the *)
(* text into chunks and dispatches sam_parse_worker for each; the caller's *)
(* sam_read1 takes the parsed chunks in order (hts_tpool_next_result_wait) *)
(* and copies their records out; sam_state_destroy closes.                 *)
(*                                                                         *)
(* A chunk is parsed whole or not at all (a bad line loses its chunk:      *)
(* hts-conformance row 27), so a chunk is one unit here and the caller     *)
(* takes a chunk's records in one step: sam_read1 looks at the shared      *)
(* state only between chunks. The pool's queue is as in BgzfMtReader: a    *)
(* worker takes the input's head while qsize - n_output > n_processing,    *)
(* NWorkers of them, and running jobs finish in any order.                 *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
  Chunks,    \* the text, chunk by chunk: "good"; "bad" (a line that does not parse); "ioerr" (the read of it fails)
  QSize,     \* the queue's qsize
  NWorkers,  \* pool threads (-@)
  Variant    \* "orig"; "fix" (below)

\* fix: sam_read1 looks at fd->errcode only when the next result in order is the NULL one, and sets errno from
\* it there; the dispatcher's read error latches the error and dispatches the NULL marker instead of shutting
\* the queue down; at EOF the dispatcher waits while the command is SAM_NONE or SAM_AT_EOF.
Fix == Variant = "fix"

VARIABLES
  dpc, di,    \* dispatcher: pc and the next chunk
  q, qShut,   \* the queue: <<[c, s]>>, c = chunk (0: the EOF marker, sam_parse_eof), s = "in" | "proc" | "done"
  errcode,    \* fd->errcode: "0", or what the first failure latched: "EIO", "EOTHER" (a worker's errno)
  cmd,        \* fd->command: "NONE", "AT_EOF", "CLOSE", "CLOSE_DONE"
  mpc,        \* the caller
  got,        \* the chunks whose records sam_read1 returned
  ret,        \* how the reading ended: "none", "eof" (-1), "err" (-2)
  merrno,     \* the caller's errno when sam_read1 returned -2: "0" (left alone), or the value it was set to
  spun        \* history: the dispatcher went round its EOF loop without waiting while the file was open

vars == <<dpc, di, q, qShut, errcode, cmd, mpc, got, ret, merrno, spun>>

Init ==
  /\ dpc = "loop" /\ di = 1 /\ q = <<>> /\ qShut = FALSE /\ errcode = "0" /\ cmd = "NONE"
  /\ mpc = "read" /\ got = <<>> /\ ret = "none" /\ merrno = "0" /\ spun = FALSE

Count(st) == Cardinality({i \in 1..Len(q) : q[i].s = st})
Latch(e) == errcode' = IF errcode = "0" THEN e ELSE errcode     \* sam_state_err keeps the first

-----------------------------------------------------------------------------
\* sam_dispatcher_read

\* The loop's top: a CLOSE stops it; else read the next chunk (bgzf_read / hread).
DLoop ==
  /\ dpc = "loop"
  /\ IF cmd = "CLOSE"
       THEN qShut' = TRUE /\ dpc' = "tidyup" /\ UNCHANGED <<q, errcode>>
     ELSE IF di > Len(Chunks)
       THEN dpc' = "eofjob" /\ UNCHANGED <<q, qShut, errcode>>
     ELSE IF Chunks[di] = "ioerr"
       THEN Latch("EIO") /\ UNCHANGED q
            /\ IF Fix THEN dpc' = "eofjob" /\ UNCHANGED qShut           \* the NULL marker after the error
                      ELSE qShut' = TRUE /\ dpc' = "tidyup"            \* err: sam_state_err; shutdown; tidyup
     ELSE dpc' = "dispatch" /\ UNCHANGED <<q, qShut, errcode>>
  /\ UNCHANGED <<di, cmd, spun>> /\ UNCHANGED <<mpc, got, ret, merrno>>

\* hts_tpool_dispatch3(sam_parse_worker), blocking while n_input >= qsize; then the CLOSE check.
DDispatch ==
  /\ dpc = "dispatch"
  /\ (Count("in") < QSize \/ qShut)
  /\ IF qShut THEN dpc' = "tidyup" /\ UNCHANGED <<q, di>>
     ELSE q' = Append(q, [c |-> di, s |-> "in"]) /\ di' = di + 1 /\ dpc' = "loop"
  /\ UNCHANGED <<qShut, errcode, cmd, spun>> /\ UNCHANGED <<mpc, got, ret, merrno>>

\* hts_tpool_dispatch(sam_parse_eof): the NULL result that ends the text.
DEofJob ==
  /\ dpc = "eofjob"
  /\ (Count("in") < QSize \/ qShut)
  /\ IF qShut THEN dpc' = "tidyup" /\ UNCHANGED q
     ELSE q' = Append(q, [c |-> 0, s |-> "in"]) /\ dpc' = "ateof"
  /\ UNCHANGED <<di, qShut, errcode, cmd, spun>> /\ UNCHANGED <<mpc, got, ret, merrno>>

\* At EOF: for (;;) { lock; if (command == SAM_NONE) cond_wait; switch: CLOSE ends it, any other unlocks and
\* goes round again }. The wait is an await: close signals after setting CLOSE, under the same mutex.
DAtEof ==
  /\ dpc = "ateof"
  /\ cmd # "NONE" /\ (Fix => cmd # "AT_EOF")
  /\ IF cmd = "CLOSE" THEN qShut' = TRUE /\ dpc' = "tidyup" /\ UNCHANGED spun
                      ELSE spun' = TRUE /\ UNCHANGED <<qShut, dpc>>     \* AT_EOF: round again, no wait
  /\ UNCHANGED <<di, q, errcode, cmd>> /\ UNCHANGED <<mpc, got, ret, merrno>>

\* tidyup: command = SAM_CLOSE_DONE.
DTidy ==
  /\ dpc = "tidyup"
  /\ cmd' = "CLOSE_DONE" /\ dpc' = "done"
  /\ UNCHANGED <<di, q, qShut, errcode, spun>> /\ UNCHANGED <<mpc, got, ret, merrno>>

Dispatcher == DLoop \/ DDispatch \/ DEofJob \/ DAtEof \/ DTidy

-----------------------------------------------------------------------------
\* sam_parse_worker on the pool: a bad chunk latches errno ? errno : EIO and returns NULL.
WTake ==
  /\ ~qShut /\ Count("in") > 0 /\ Count("proc") < NWorkers /\ QSize - Count("done") > Count("proc")
  /\ LET i == CHOOSE i \in 1..Len(q) : q[i].s = "in" /\ \A j \in 1..i-1 : q[j].s # "in"
     IN q' = [q EXCEPT ![i].s = "proc"]
  /\ UNCHANGED errcode
WFinish ==
  /\ \E i \in 1..Len(q) :
       /\ q[i].s = "proc"
       /\ q' = [q EXCEPT ![i].s = "done"]
       /\ IF q[i].c > 0 /\ Chunks[q[i].c] = "bad"
            THEN \E e \in {"EIO", "EOTHER"} : Latch(e)
            ELSE UNCHANGED errcode
Worker ==
  /\ (WTake \/ WFinish)
  /\ UNCHANGED <<dpc, di, qShut, cmd, spun>> /\ UNCHANGED <<mpc, got, ret, merrno>>

-----------------------------------------------------------------------------
\* The caller: sam_read1 between chunks, then hts_close.
Hd == q[1]
\* The result is NULL: a bad chunk or the EOF marker.
NullResult == Hd.c = 0 \/ Chunks[Hd.c] = "bad"

\* sam_read1 with no chunk in hand: the unlocked look at fd->errcode, then at the command (under command_m).
MRead ==
  /\ mpc = "read"
  /\ IF ~Fix /\ errcode # "0"                                \* "In case reader failed": errno = fd->errcode
       THEN ret' = "err" /\ merrno' = errcode /\ mpc' = "close"
     ELSE IF cmd = "AT_EOF"
       THEN ret' = "eof" /\ mpc' = "close" /\ UNCHANGED merrno
     ELSE mpc' = "next" /\ UNCHANGED <<ret, merrno>>
  /\ UNCHANGED <<dpc, di, q, qShut, errcode, cmd, got, spun>>

\* hts_tpool_next_result_wait, then the result: NULL ends the reading, else the chunk's records.
MNext ==
  /\ mpc = "next"
  /\ IF qShut                                                \* NULL during shutdown: return -2
       THEN ret' = "err" /\ mpc' = "close" /\ UNCHANGED <<q, got, cmd>>
            /\ merrno' = IF Fix THEN errcode ELSE merrno
     ELSE /\ Len(q) > 0 /\ Hd.s = "done"
          /\ q' = Tail(q)
          /\ IF NullResult
               THEN /\ cmd' = "AT_EOF" /\ mpc' = "close" /\ UNCHANGED got
                    /\ ret' = IF errcode # "0" THEN "err" ELSE "eof"
                    /\ merrno' = IF Fix /\ errcode # "0" THEN errcode ELSE merrno
               ELSE got' = Append(got, Hd.c) /\ mpc' = "read" /\ UNCHANGED <<cmd, ret, merrno>>
  /\ UNCHANGED <<dpc, di, qShut, errcode, spun>>

\* sam_state_destroy: CLOSE, then wait (polling) until the dispatcher says CLOSE_DONE.
MClose ==
  /\ mpc = "close"
  /\ cmd' = (IF cmd # "CLOSE_DONE" THEN "CLOSE" ELSE cmd) /\ mpc' = "closing"
  /\ UNCHANGED <<dpc, di, q, qShut, errcode, got, ret, merrno, spun>>
MClosing ==
  /\ mpc = "closing" /\ cmd = "CLOSE_DONE"
  /\ mpc' = "done"
  /\ UNCHANGED <<dpc, di, q, qShut, errcode, cmd, got, ret, merrno, spun>>

Main == MRead \/ MNext \/ MClose \/ MClosing

Finished == mpc = "done" /\ dpc = "done" /\ UNCHANGED vars

Next == Dispatcher \/ Worker \/ Main \/ Finished
Spec == Init /\ [][Next]_vars /\ WF_vars(Dispatcher) /\ WF_vars(Worker) /\ WF_vars(Main)

-----------------------------------------------------------------------------
FirstBad == IF \E i \in 1..Len(Chunks) : Chunks[i] # "good"
              THEN CHOOSE i \in 1..Len(Chunks) : Chunks[i] # "good" /\ \A j \in 1..i-1 : Chunks[j] = "good"
              ELSE Len(Chunks) + 1

\* Every record before the first bad chunk comes back, and nothing after it.
NoGoodChunkLost == mpc = "done" => got = [i \in 1..FirstBad - 1 |-> i]

\* -2 comes with errno set to the latched error, so the message is the same on every run.
ErrnoSet == (mpc = "done" /\ ret = "err") => merrno = errcode

\* The reading ends in -2 exactly when the text has a bad or unreadable chunk.
RightEnd == mpc = "done" => (ret = "err" <=> FirstBad <= Len(Chunks))

\* The dispatcher does not spin while the file is open after EOF.
NoSpin == ~spun

Terminates == <>(mpc = "done")
=============================================================================
