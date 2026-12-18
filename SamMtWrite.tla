----------------------------- MODULE SamMtWrite -----------------------------
(***************************************************************************)
(* htslib 1.25's threaded SAM writer to an uncompressed hFILE (sam.c       *)
(* sam_dispatcher_write, hfile.h hwrite, hfile.c hwrite2, flush_buffer,    *)
(* hflush) and samtools' hts_flush(samtools_stdout) before an error        *)
(* message (sam_utils.c vprint_error_core), which reaches hflush on the    *)
(* same hFILE from the main thread (htslib#2243).                          *)
(*                                                                         *)
(* The hFILE is its buffer (cells 1..Cap) and fp->begin (beg). hwrite is   *)
(* three steps: load begin and work out the room; memcpy at that place;    *)
(* begin += n (a read-modify-write of the current begin). flush_buffer is  *)
(* one step per write(2), each writing part or all of cells 1..begin as a  *)
(* pipe may, then begin = buffer. Formatting on the pool is left out: the  *)
(* writer gets chunk i once the main thread has dispatched it.             *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS
  N,        \* chunks (each one record: its name, then its newline)
  Cap,      \* the hFILE buffer's size, in tokens
  Variant   \* "orig"; "lock" (one mutex around the writer's hwrite and hts_flush's hflush);
            \* "drain" (hts_flush waits until the writer has written every dispatched chunk and is idle);
            \* "skip" (samtools does not flush a threaded output)

Rec(i) == <<i, 0>>                 \* the record's name (its number), then a newline (0)
Expected(k) == IF k = 0 THEN <<>> ELSE [j \in 1..2*k |-> IF j % 2 = 1 THEN (j + 1) \div 2 ELSE 0]

VARIABLES
  cells, beg,      \* the hFILE buffer and fp->begin
  out,             \* what has gone into the pipe
  avail,           \* chunks the main thread has dispatched
  shut,            \* the queue is shut down (sam_state_destroy)
  wpc, wi, wp, wn, wrem, wfp,   \* writer: pc, chunk, begin as loaded, bytes in this memcpy, bytes still to copy, flush cursor
  mpc, mfp,        \* main thread: pc, flush cursor
  k,               \* chunks dispatched before the error
  hlock            \* "lock": who holds the hFILE mutex

vars == <<cells, beg, out, avail, shut, wpc, wi, wp, wn, wrem, wfp, mpc, mfp, k, hlock>>

Init ==
  /\ cells = [j \in 1..Cap |-> 99] /\ beg = 0 /\ out = <<>>
  /\ avail = 0 /\ shut = FALSE
  /\ wpc = "next" /\ wi = 1 /\ wp = 0 /\ wn = 0 /\ wrem = 0 /\ wfp = 0
  /\ mpc = "dispatch" /\ mfp = 0 /\ k = 0 /\ hlock = "none"

Lock == Variant = "lock"
Tok(i, j) == Rec(i)[j]     \* the j-th token of chunk i

-----------------------------------------------------------------------------
\* sam_dispatcher_write: next_result_wait, then hwrite(fp->fp.hfile, gl->data, gl->data_size).
WNext ==
  /\ wpc = "next"
  /\ IF wi <= avail
       THEN /\ (Lock => hlock = "none") /\ hlock' = IF Lock THEN "w" ELSE hlock
            /\ wrem' = 2 /\ wpc' = "load" /\ UNCHANGED <<wi, wp, wn, wfp>>
     ELSE /\ shut /\ wpc' = "done" /\ UNCHANGED <<wi, wp, wn, wrem, wfp, hlock>>
  /\ UNCHANGED <<cells, beg, out, avail, shut, mpc, mfp, k>>

\* hwrite: n = limit - begin; n = min(n, nbytes). (Empty buffer and too little room goes to hwrite2 at once;
\* with Cap >= 2 that does not happen to a two-token record.)
WLoad ==
  /\ wpc = "load"
  /\ wp' = beg
  /\ LET room == Cap - beg IN wn' = IF room < wrem THEN room ELSE wrem
  /\ wpc' = "copy"
  /\ UNCHANGED <<cells, beg, out, avail, shut, wi, wrem, wfp, mpc, mfp, k, hlock>>

\* memcpy(fp->begin, src, n), at the begin it loaded. (Writing past the buffer's end is cut off at Cap.)
WCopy ==
  /\ wpc = "copy"
  /\ LET first == 2 - wrem + 1 IN
       cells' = [j \in 1..Cap |-> IF j > wp /\ j <= wp + wn THEN Tok(wi, first + (j - wp) - 1) ELSE cells[j]]
  /\ wpc' = "bump"
  /\ UNCHANGED <<beg, out, avail, shut, wi, wp, wn, wrem, wfp, mpc, mfp, k, hlock>>

\* fp->begin += n; all copied: the chunk is done; else hwrite2: flush_buffer, then copy the rest.
WBump ==
  /\ wpc = "bump"
  /\ beg' = IF beg + wn > Cap THEN Cap ELSE beg + wn
  /\ wrem' = wrem - wn
  /\ IF wrem - wn = 0
       THEN wpc' = "next" /\ wi' = wi + 1 /\ hlock' = (IF Lock THEN "none" ELSE hlock) /\ UNCHANGED wfp
       ELSE wpc' = "flush" /\ wfp' = 0 /\ UNCHANGED <<wi, hlock>>
  /\ UNCHANGED <<cells, out, avail, shut, wp, wn, mpc, mfp, k>>

\* flush_buffer from cursor c: while (buffer < fp->begin) write(buffer, fp->begin - buffer) (part or all of
\* it); then fp->begin = fp->buffer.
FlushStep(c, setc(_), done) ==
  IF c < beg
    THEN \E m \in 1..(beg - c) :
           /\ out' = out \o [j \in 1..m |-> cells[c + j]]
           /\ setc(c + m)
           /\ UNCHANGED beg
    ELSE beg' = 0 /\ UNCHANGED out /\ done

WFlush ==
  /\ wpc = "flush"
  /\ FlushStep(wfp, LAMBDA x : wfp' = x /\ UNCHANGED wpc, wpc' = "load" /\ UNCHANGED wfp)
  /\ UNCHANGED <<cells, avail, shut, wi, wp, wn, wrem, mpc, mfp, k, hlock>>

Writer == WNext \/ WLoad \/ WCopy \/ WBump \/ WFlush

-----------------------------------------------------------------------------
\* The main thread: dispatches chunks; on the error, hts_flush (hflush) unless skipped; then hts_close:
\* sam_state_destroy drains, shuts the queue and joins the writer; hclose flushes what is left.
MDispatch ==
  /\ mpc = "dispatch" /\ avail < N
  /\ avail' = avail + 1
  /\ UNCHANGED <<cells, beg, out, shut, wpc, wi, wp, wn, wrem, wfp, mpc, mfp, k, hlock>>

MError ==
  /\ mpc = "dispatch" /\ avail > 0
  /\ k' = avail
  /\ mpc' = IF Variant = "skip" THEN "close" ELSE "hflush"
  /\ mfp' = 0
  /\ UNCHANGED <<cells, beg, out, avail, shut, wpc, wi, wp, wn, wrem, wfp, hlock>>

MHflush ==
  /\ mpc = "hflush"
  /\ CASE Variant = "lock"  -> hlock = "none" /\ hlock' = "m"
       [] Variant = "drain" -> wi > avail /\ wpc = "next" /\ UNCHANGED hlock
       [] OTHER             -> UNCHANGED hlock
  /\ mpc' = "hflushing"
  /\ UNCHANGED <<cells, beg, out, avail, shut, wpc, wi, wp, wn, wrem, wfp, mfp, k>>

MHflushing ==
  /\ mpc = "hflushing"
  /\ FlushStep(mfp, LAMBDA x : mfp' = x /\ UNCHANGED <<mpc, hlock>>,
               mpc' = "close" /\ UNCHANGED mfp /\ hlock' = IF Lock THEN "none" ELSE hlock)
  /\ UNCHANGED <<cells, avail, shut, wpc, wi, wp, wn, wrem, wfp, k>>

MClose ==
  /\ mpc = "close"
  /\ shut' = TRUE /\ mpc' = "join"
  /\ UNCHANGED <<cells, beg, out, avail, wpc, wi, wp, wn, wrem, wfp, mfp, k, hlock>>

MJoin ==
  /\ mpc = "join" /\ wpc = "done"
  /\ mpc' = "hclose" /\ mfp' = 0
  /\ UNCHANGED <<cells, beg, out, avail, shut, wpc, wi, wp, wn, wrem, wfp, k, hlock>>

MHclose ==
  /\ mpc = "hclose"
  /\ FlushStep(mfp, LAMBDA x : mfp' = x /\ UNCHANGED mpc, mpc' = "done" /\ UNCHANGED mfp)
  /\ UNCHANGED <<cells, avail, shut, wpc, wi, wp, wn, wrem, wfp, k, hlock>>

Main == MDispatch \/ MError \/ MHflush \/ MHflushing \/ MClose \/ MJoin \/ MHclose

Finished == mpc = "done" /\ UNCHANGED vars
Next == Writer \/ Main \/ Finished
Spec == Init /\ [][Next]_vars /\ WF_vars(Writer) /\ WF_vars(Main)

-----------------------------------------------------------------------------
IsPrefix(s, t) == Len(s) <= Len(t) /\ \A j \in 1..Len(s) : s[j] = t[j]

\* What the pipe gets is always the records in order, each once and whole.
OutIsPrefix == IsPrefix(out, Expected(N))

\* After the close the pipe has every dispatched record, once.
Complete == mpc = "done" => out = Expected(k)

Terminates == <>(mpc = "done")
=============================================================================
