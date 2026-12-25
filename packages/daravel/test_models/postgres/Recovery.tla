------------------------------ MODULE Recovery ------------------------------
EXTENDS Naturals, Sequences

(* One connection of the pool. A has it first, with a single write or with a
   DB.transaction; B waits, and then writes once on the same connection or on
   the one that takes its place.
     c  what the client knows, and where it is
     s  the session on the server
     k  the cancel request, on a connection of its own
     h  what has happened: nobody's knowledge
   The mark "fence" in a comment is for mutants.sh. *)
CONSTANTS Jobs,       \* what A does: "Write", "Tx"
          Attempts    \* of DB.transaction
VARIABLES c, s, k, h
vars == <<c, s, k, h>>

Who == {"A","B"}
RetryCodes == {"40P01","40001"}
NoKey == [at |-> "-", mine |-> FALSE, heard |-> FALSE]
NoMessage == [op |-> "-", front |-> "off", kept |-> FALSE, begins |-> FALSE, sets |-> FALSE]
\* srv: how far the server is with the message m. wire: what it has answered
\* and the client has not read. sig: a cancel that has reached the statement.
Session(kept) ==
    [open |-> FALSE, failed |-> FALSE, dirty |-> FALSE, kept |-> kept,
     srv |-> "-", m |-> NoMessage,
     pend |-> FALSE, wire |-> <<>>, sig |-> "-"]
New(i,job) ==
    [id |-> i, job |-> job, pc |-> "ask", op |-> IF job = "Tx" THEN "Work" ELSE "Write",
     attempt |-> 1, got |-> "-", tag |-> FALSE, paid |-> TRUE, bound |-> FALSE,
     front |-> IF job = "Tx" THEN "off" ELSE "kept", kept |-> TRUE, reused |-> FALSE,
     begun |-> FALSE, sp |-> FALSE, left |-> "-", ended |-> "-",
     late |-> FALSE, asked |-> FALSE, withdrawn |-> FALSE, spent |-> FALSE,
     retry |-> FALSE, result |-> "-"]
Init ==
    /\ \E job \in Jobs, sp \in BOOLEAN :
          /\ sp => job = "Tx"
          /\ c = [New("A",job) EXCEPT !.sp = sp]
    /\ \E kept \in {"none","good"} : s = Session(kept)
    /\ k = NoKey
    /\ h = [saved |-> [i \in Who |-> 0], runs |-> [i \in Who |-> 0], late |-> {},
            tells |-> [i \in Who |-> "-"], sends |-> 0, sent |-> "-",
            stale |-> FALSE, alone |-> FALSE, badLoan |-> FALSE, badCommit |-> FALSE]

i == c.id
Alive == c.pc \in {"queue","wait","cool"}
\* What may still be saved when nobody listens any more.
Saves(m) == m.op \in {"Write","Commit","OwnCommit"}
Cancellable == c.op \notin {"Commit","Rollback"}
\* The cancel was sent, and the client has not heard that it was passed on.
Underway == k.at \in {"sent","passed"} /\ ~k.heard
\* That of this call was sent, whatever has become of it.
WasSent == c.asked /\ k.at # "dial"

-----------------------------------------------------------------------------
\* The client.

\* PgWirePool.takeReady/acquire. The request can have gone meanwhile
\* (TransactionLevel.throwIfGivenUp, _limited).
Withdraw ==
    /\ c.pc = "ask" /\ ~c.withdrawn
    /\ c' = [c EXCEPT !.withdrawn = TRUE] /\ UNCHANGED <<s,k,h>>
Loan(clean) ==
    /\ c' = [c EXCEPT !.pc = "queue"]
    /\ h' = [h EXCEPT !.badLoan = @ \/ ~clean]
Checkout ==
    /\ c.pc = "ask"
    /\ IF c.withdrawn                                            \* gone fence
       THEN c' = [c EXCEPT !.pc = "free", !.result = "cancelled"] /\ UNCHANGED <<s,h>>
       ELSE \* _madeReady: DISCARD ALL, which takes the kept statements along.
          /\ IF s.dirty                                          \* reset fence
             THEN s' = [s EXCEPT !.dirty = FALSE, !.kept = "none"] ELSE UNCHANGED s
          /\ Loan(~s'.dirty /\ ~s.open /\ s.srv = "-" /\ s.wire = <<>>)
    /\ UNCHANGED k

\* _writeTo/_flush: all of it is with the socket, or the client takes it so.
\* What is owed goes in front, before the same Sync.
Message ==
    [op |-> c.op, front |-> c.front,
     kept |-> c.kept /\ s.kept # "none" /\ c.op \in {"Write","Work"},
     begins |-> c.job = "Tx" /\ ~c.begun, sets |-> c.sp /\ ~c.begun]
Hand(m) ==
    /\ s' = [s EXCEPT !.srv = "sent", !.m = m, !.wire = <<>>]
    /\ k' = [k EXCEPT !.mine = FALSE]
    /\ h' = [h EXCEPT !.sends = @ + 1, !.sent = c.op,
                      !.stale = @ \/ c.withdrawn \/ c.late,
                      !.badCommit = @ \/ (c.op = "Commit" /\ (s.failed \/ c.left = "parent"))]
Waits(d,m) ==
    [d EXCEPT !.pc = "wait", !.got = "-", !.tag = FALSE, !.bound = FALSE,
              !.front = m.front, !.reused = m.kept, !.paid = m.front = "off" /\ ~m.begins, !.begun = @ \/ m.begins]
\* A kept statement has its front; one that is parsed anew has none, and none in
\* a session that has refused it before.
Send ==
    /\ c.pc = "queue"
    /\ ~(c.spent /\ Underway)                                    \* blocked fence
    /\ \E front \in {"off"} \cup (IF Message.kept THEN {c.front} ELSE {}) :
          LET m == [Message EXCEPT !.front = front] IN Hand(m) /\ c' = Waits(c,m)

\* _deadlinePassed, a little after the time is up.
TimeUp ==
    /\ c.pc = "wait" /\ Cancellable /\ ~c.late
    /\ c' = [c EXCEPT !.late = TRUE] /\ UNCHANGED <<s,k,h>>
Dial ==
    /\ c.pc = "wait" /\ c.late /\ ~c.asked /\ k.at = "-"
    /\ c' = [c EXCEPT !.asked = TRUE]
    /\ k' = [NoKey EXCEPT !.at = "dial", !.mine = TRUE] /\ UNCHANGED <<s,h>>
\* _cancel, when its connection is open: not for a call that has its answer.
Dispatch ==
    /\ k.at = "dial"
    /\ k' = IF c.pc = "wait" /\ k.mine                           \* identity fence
            THEN [k EXCEPT !.at = "sent"] ELSE NoKey
    /\ UNCHANGED <<c,s,h>>

End(r) == [c EXCEPT !.pc = "back", !.result = r]
Go(op) == [c EXCEPT !.pc = "queue", !.op = op, !.late = FALSE, !.asked = FALSE]
Undone(retry) == [Go("Rollback") EXCEPT !.result = "aborted", !.retry = retry]
IsError(w) == w \notin {"-","ok","BEGIN","COMMIT","ROLLBACK"}
\* 57014 for our cancel, and for a statement_timeout of the server. The client
\* cannot rely on what tells the two apart, and takes them for the same.
IsStopped(w) == w \in {"57014","timeout"}
\* _runsWithoutFront and _staleCode: refused before it was bound, for what the
\* client keeps on the server or puts in front.
RefusedForUs ==
    /\ c.op = "Write" /\ IsError(c.got) /\ ~IsStopped(c.got)
    /\ ~c.asked
    /\ \/ ~c.paid                                                \* paid fence
       \/ c.reused /\ c.got \in {"42","26000"}
          /\ ~c.bound                                            \* bound fence

\* What the body of the transaction does with the answer to a statement of it,
\* and what DB.transaction makes of that. An error that the body caught fails the
\* transaction all the same, unless a savepoint heals it.
OwnEnds == {Go("OwnCommit"), Go("OwnRollback")}
OfWork ==
    LET fine == ~IsError(c.got)
        fails == Undone(c.got \in RetryCodes)
    IN
    \* BEGIN itself was refused: there is nothing to roll back.
    IF ~s.open THEN {[End("aborted") EXCEPT !.retry = c.got \in RetryCodes]}
    ELSE IF c.left = "parent" THEN      {Undone(FALSE)}       \* child fence
    ELSE IF c.left = "child" THEN {IF fine THEN Go("Commit") ELSE fails}
    ELSE IF fine
         THEN {Go("Commit"), Undone(FALSE)} \cup OwnEnds
              \cup (IF c.sp THEN {Go("Undo")} ELSE {})
         \* Refused with what is owed: only ROLLBACK is sent after it.
         ELSE {fails} \cup (IF ~c.paid THEN {}
              ELSE OwnEnds \cup (IF c.sp THEN {Go("Undo")} ELSE {}))
OfUndo ==
    IF ~IsError(c.got) THEN {Go("Commit")} \cup OwnEnds
    ELSE {IF TRUE THEN Undone(FALSE) ELSE Go("Commit")}          \* poison fence
\* The client goes by the tag. After its own end the body may return, or go on:
\* then nothing more of it is sent.
OfOwnEnd ==
    {IF c.got \in {"COMMIT"} THEN End("success") ELSE End("ended"),  \* tag fence
     IF TRUE THEN End("ended") ELSE Go("Work")}                  \* alone fence
    \cup (IF IsError(c.got) THEN {End("aborted")} ELSE {})
OfWrite(got) ==
    CASE got = "ok" -> "success" [] IsStopped(got) -> "stopped" [] OTHER -> "error"
Answered ==
    CASE c.op = "Write" -> {End(OfWrite(c.got))}
      [] c.op = "Work" -> OfWork
      [] c.op = "Undo" -> OfUndo
      [] c.op \in {"OwnCommit","OwnRollback"} -> OfOwnEnd
      [] c.op = "Commit" ->
         {IF c.got = "COMMIT" THEN End("success")
          ELSE [End("aborted") EXCEPT !.retry = c.got \in RetryCodes]}
      [] c.op = "Rollback" -> {End("aborted")}

\* PgWireConnection._ready.
Again ==
    LET m == [Message EXCEPT
              !.kept = @ /\ ~c.paid,
              \* 26000: the server has lost it, so it is prepared again. Only
              \* once: something in between may say so for ever.
              !.front = IF c.got = "26000" /\ ~c.paid
                           /\ c.front = "kept"                   \* forgotten fence
                        THEN "new" ELSE "off"] IN
    /\ Hand(m) /\ c' = Waits(c,m)
Ready ==
    /\ c.pc = "wait" /\ s.wire = <<"Z">>
    /\ IF RefusedForUs /\ ~c.late                                \* time fence
       THEN Again
       ELSE /\ s' = [s EXCEPT !.wire = <<>>] /\ UNCHANGED <<k,h>>
            /\ IF RefusedForUs THEN c' = End("stopped")
               ELSE IF IsStopped(c.got)
               THEN IF Underway                                  \* cool fence
                    THEN c' = [c EXCEPT !.pc = "cool"] ELSE c' \in Answered
               \* Also when it was passed on: it may still hit what comes next.
               ELSE \E d \in Answered : c' = [d EXCEPT !.spent = @ \/ WasSent]
\* The server closes the cancel's connection once it has passed the cancel on.
CancelEnds ==
    /\ Underway
    /\ k.at = "passed"                                           \* channel fence
    /\ k' = IF k.at = "passed" THEN NoKey ELSE [k EXCEPT !.heard = TRUE]
    /\ UNCHANGED <<s,h>>
    /\ IF c.pc = "cool" THEN c' \in Answered ELSE UNCHANGED c

\* _message, one after the other.
Read ==
    /\ c.pc = "wait" /\ s.wire # <<>>
    /\ LET w == Head(s.wire) IN
       /\ w \notin {"Z","F"}
       /\ s' = [s EXCEPT !.wire = Tail(@)]
       /\ c' = CASE w = "front" -> [c EXCEPT !.paid = TRUE]
                 [] w = "bound" -> [c EXCEPT !.bound = TRUE]
                 [] OTHER -> [c EXCEPT !.got = w, !.tag = @ \/ ~IsError(w)]
    /\ UNCHANGED <<k,h>>

\* What the caller of a write is told when the connection is gone: _errorOfLost,
\* QueryExceptionExecutor.explain. "limit": _givenUp, or the cancel failed.
LostWrite(cause) ==
    IF c.pc = "queue" THEN "unreachable"
    ELSE IF c.pc = "cool" THEN "stopped"
    ELSE IF cause = "limit" THEN "NotCancelled"
    ELSE IF RefusedForUs THEN "unreachable"
    ELSE IF IsError(c.got) THEN OfWrite(c.got)
    ELSE IF cause = "fatal" /\ ~c.tag THEN "unreachable"         \* word fence
    ELSE "UnknownWrite"                                          \* uncertain fence
\* And that of DB.transaction: unknownCommit.
LostCommit ==
    IF c.pc = "queue" THEN "aborted"                             \* unsent fence
    ELSE IF c.got = "COMMIT" THEN "success"
    ELSE IF IsError(c.got) THEN "aborted"
    ELSE "UnknownCommit"                                         \* detach fence
\* A COMMIT of the body is in doubt as a write is.
LostOwnCommit ==
    IF c.pc = "wait" /\ ~IsError(c.got) THEN "UnknownWrite"      \* own fence
    ELSE "aborted"
Lost(cause) ==
    CASE c.op = "Write" -> End(LostWrite(cause))
      [] c.op = "Commit" ->
         [End(LostCommit) EXCEPT !.retry = c.pc = "wait" /\ c.got \in RetryCodes]
      [] c.op = "OwnCommit" -> End(LostOwnCommit)
      [] c.op = "Work" ->
         [End("aborted") EXCEPT !.retry = c.pc = "wait" /\ c.got \in RetryCodes]
      [] OTHER -> End("aborted")
\* _shut. It takes nothing back: the server goes on with what it has.
Shut(cause) ==
    /\ c' = [Lost(cause) EXCEPT !.spent = TRUE]
    /\ s' = Session("none") /\ k' = NoKey
    /\ h' = IF cause # "fatal" /\ Saves(s.m) /\ ~s.failed
               /\ (s.pend \/ s.srv \in {"sent","front","run","work"})
            THEN [h EXCEPT !.late = @ \cup {i}] ELSE h
\* Or a pooler says that it has lost the server, or may have (isPoolerInDoubt):
\* that is no more than a connection that ends.
Cut == Alive /\ Shut("end")
\* The last word of the server, 57P01.
Fatal == c.pc = "wait" /\ s.wire = <<"F">> /\ Shut("fatal")
CancelFails ==
    /\ Alive /\ (Underway \/ (k.at = "dial" /\ k.mine /\ c.pc = "wait"))
    /\ Shut("limit")
\* The end of the time, that for the cancel included.
Limit ==
    /\ c.pc = "wait" /\ (~Cancellable \/ c.asked)                \* watchdog fence
    /\ Shut("limit")

\* The body returns and has not waited for its statement, or for a nested
\* transaction. _drained and _checkedBody do.
Returns ==
    /\ c.pc = "wait" /\ c.op = "Work" /\ c.left = "-"
    /\ \E left \in {"child"} \cup (IF c.sp THEN {"parent"} ELSE {}) :
          c' = [c EXCEPT !.left = left]
    /\ UNCHANGED <<s,k,h>>
Early ==
    /\ c.pc = "wait" /\ c.op = "Work" /\ c.left # "-"
    /\ FALSE                                                     \* drain fence
    /\ c' = Go("Commit") /\ UNCHANGED <<s,k,h>>

\* PgWirePool.giveBack, _mayStay.
Back ==
    /\ c.pc = "back"
    /\ c' = [c EXCEPT !.pc = "free"]
    /\ IF \/ s.open                                              \* idle fence
          \/ c.spent                                             \* spent fence
       THEN s' = Session("none") /\ k' = NoKey ELSE UNCHANGED <<s,k>>
    /\ UNCHANGED h
\* DatabaseManager.transaction: only after an abort that is certain.
Retry ==
    /\ c.pc = "free" /\ c.job = "Tx" /\ c.attempt < Attempts
    /\ c.retry                                                   \* replay fence
    /\ c' = [New("A","Tx") EXCEPT !.sp = c.sp, !.attempt = c.attempt + 1]
    /\ UNCHANGED <<s,k,h>>
Tell ==
    /\ c.pc = "free"
    /\ ~(c.retry /\ c.attempt < Attempts)
    /\ h' = [h EXCEPT !.tells[i] = c.result, !.sends = 0, !.sent = "-"]
    /\ c' = IF i = "A" THEN New("B","Write") ELSE [c EXCEPT !.pc = "done"]
    /\ UNCHANGED <<s,k>>

-----------------------------------------------------------------------------
\* The server, and what comes between.

Says(words,srv) == [s EXCEPT !.wire = @ \o words, !.srv = srv]
Stops == {"timeout"} \cup (IF s.sig = "-" THEN {} ELSE {"57014"})
Arrive ==
    /\ s.srv = "sent"
    /\ s' = [s EXCEPT !.srv = IF s.m.front # "off" \/ s.m.begins THEN "front" ELSE "run"]
    /\ UNCHANGED <<c,k,h>>
\* What goes in front, up to the first error: after one the server skips all up
\* to the Sync.
Front ==
    /\ s.srv = "front"
    /\ \/ s' = [Says(<<"front">>,"run") EXCEPT !.open = @ \/ s.m.begins]
       \/ \E w \in {"error"} \cup Stops \cup (IF s.m.front # "off" THEN {"26000"} ELSE {}),
             open \in {s.open} \cup {s.m.sets} :
             s' = [Says(<<w>>,"sync") EXCEPT !.open = open, !.failed = open]
    /\ UNCHANGED <<c,k,h>>
\* One that is parsed is kept from its third time on.
Bind ==
    /\ s.srv = "run"
    /\ IF s.m.kept /\ s.kept = "stale"
       THEN /\ \E w \in {"42","26000"} : s' = [Says(<<w>>,"sync") EXCEPT !.failed = s.open]
            /\ UNCHANGED h
       ELSE /\ \E keeps \in IF s.m.kept THEN {"good"} ELSE {"good","none"} :
                  s' = [Says(<<"bound">>,"work") EXCEPT
                        !.kept = IF s.m.op \in {"Write","Work"} THEN keeps ELSE @]
            /\ h' = [h EXCEPT !.runs[i] = IF s.m.op = "Write" THEN @ + 1 ELSE @]
    /\ UNCHANGED <<c,k>>
Refuses(words) ==
    \E w \in words : s' = [Says(<<w>>,"sync") EXCEPT !.failed = s.open]
Commits ==
    \/ /\ ~s.failed /\ s' = [Says(<<"COMMIT">>,"sync") EXCEPT !.open = FALSE]
       /\ h' = [h EXCEPT !.saved[i] = IF s.open THEN @ + 1 ELSE @]
    \/ /\ s.failed /\ s' = [Says(<<"ROLLBACK">>,"sync") EXCEPT !.open = FALSE, !.failed = FALSE]
       /\ UNCHANGED h
    \* A deferred constraint, say.
    \/ /\ ~s.failed /\ s.open
       /\ \E w \in {"error","40001"} \cup Stops : s' = [Says(<<w>>,"sync") EXCEPT !.open = FALSE]
       /\ UNCHANGED h
Execute ==
    /\ s.srv = "work"
    /\ CASE s.m.op = "Write" ->
              /\ \/ s' = [Says(<<"ok">>,"sync") EXCEPT !.pend = TRUE]
                 \/ i = "A" /\ s' = [Says(<<"BEGIN">>,"sync") EXCEPT !.open = TRUE]
                 \* "42" of a function that it called, for one.
                 \/ Refuses({"error","42"} \cup Stops)
              /\ UNCHANGED h
         [] s.m.op = "Work" ->
              /\ \/ s' = Says(<<"ok">>,"sync") \/ Refuses({"error","40P01"} \cup Stops)
              /\ h' = [h EXCEPT !.alone = @ \/ ~s.open]
         [] s.m.op = "Undo" ->
              /\ \/ s' = [Says(<<"ok">>,"sync") EXCEPT !.failed = FALSE]
                 \/ Refuses({"error"} \cup Stops)
              /\ UNCHANGED h
         [] s.m.op \in {"Commit","OwnCommit"} -> Commits
         [] s.m.op \in {"Rollback","OwnRollback"} ->
              /\ s' = [Says(<<"ROLLBACK">>,"sync") EXCEPT !.open = FALSE, !.failed = FALSE]
              /\ UNCHANGED h
    /\ UNCHANGED <<c,k>>
\* A single write is saved here, after its tag, or refused here after all.
Sync ==
    /\ s.srv = "sync"
    /\ LET done == [s EXCEPT !.srv = "-", !.m = NoMessage, !.pend = FALSE, !.sig = "-"] IN
       \/ /\ s' = [done EXCEPT !.wire = Append(@,"Z")]
          /\ h' = [h EXCEPT !.saved[i] = IF s.pend THEN @ + 1 ELSE @]
       \/ /\ s.pend /\ UNCHANGED h
          /\ \E w \in {"error"} \cup Stops : s' = [done EXCEPT !.wire = @ \o <<w,"Z">>]
    /\ UNCHANGED <<c,k>>
\* pg_terminate_backend. It can come between the COMMIT and the word of it.
Die ==
    /\ s.srv # "-"
    /\ s' = [s EXCEPT !.srv = "-", !.m = NoMessage, !.pend = FALSE, !.wire = Append(@,"F")]
    /\ \/ UNCHANGED h
       \/ /\ \/ s.pend
             \/ s.srv = "work" /\ s.m.op \in {"Commit","OwnCommit"} /\ s.open /\ ~s.failed
          /\ h' = [h EXCEPT !.saved[i] = @ + 1]
    /\ UNCHANGED <<c,k>>
LateRun ==
    /\ \E j \in h.late : h' = [h EXCEPT !.late = @ \ {j}, !.saved[j] = @ + 1]
    /\ UNCHANGED <<c,s,k>>

\* The cancel reaches the server whenever it does, and what runs there then. A
\* session that waits for a command ignores it.
Pass ==
    /\ k.at = "sent" /\ k' = [k EXCEPT !.at = "passed"]
    /\ s' = [s EXCEPT !.sig = IF s.srv \in {"-","sent"} THEN @
                              ELSE IF k.mine THEN "mine" ELSE "other"]
    /\ UNCHANGED <<c,h>>
\* Somebody changes the table, or a function has the session forget all that is
\* prepared (DEALLOCATE ALL).
Alter ==
    /\ s.kept = "good" /\ s' = [s EXCEPT !.kept = "stale"] /\ UNCHANGED <<c,k,h>>
\* The application changes the session.
Setting ==
    /\ i = "A" /\ c.pc = "queue" /\ ~c.begun /\ ~s.dirty
    /\ s' = [s EXCEPT !.dirty = TRUE] /\ UNCHANGED <<c,k,h>>

Local == Checkout \/ Send \/ TimeUp \/ Dial \/ Dispatch \/ Ready \/ Read \/ Fatal
         \/ CancelEnds \/ CancelFails \/ Limit \/ Back \/ Retry \/ Tell \/ Early
Around == Withdraw \/ Returns \/ Cut \/ Arrive \/ Front \/ Bind \/ Execute \/ Sync
          \/ Die \/ LateRun \/ Pass \/ Alter \/ Setting
Done == c.pc = "done" /\ UNCHANGED vars
Next == Local \/ Around \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(Local)

-----------------------------------------------------------------------------
Told(words) == {j \in Who : h.tells[j] \in words}
Nothing == {"unreachable","error","stopped","cancelled","aborted"}
SuccessSaved == \A j \in Told({"success"}) : h.saved[j] = 1
NothingSaved == \A j \in Told(Nothing) : h.saved[j] = 0
Once == \A j \in Who : h.saved[j] <= 1
RunsOnce == \A j \in Who : h.runs[j] <= 1
\* Doubt is for what was sent, and a COMMIT is another doubt than a write.
DoubtSent ==
    c.pc = "free" =>
       /\ c.result = "UnknownCommit" => h.sent = "Commit"
       /\ c.result = "UnknownWrite" => h.sent \in {"Write","OwnCommit"}
CancelIsolation == s.sig # "other"
CleanLease == ~h.badLoan
Drain == c.pc = "queue" /\ c.op \in {"Commit","Rollback"} => s.srv = "-" /\ s.wire = <<>>
NoStaleSend == ~h.stale
NoPoisonCommit == ~h.badCommit
NothingAlone == ~h.alone
FewSends == c.job = "Write" => h.sends <= 4
Heard == \A j \in Who : <>(h.tells[j] # "-")
=============================================================================
