------------------------------- MODULE Shared -------------------------------
EXTENDS Naturals, Sequences, FiniteSets

(* Reads of several callers that go together over one connection of the pool,
   and W, a transaction or a write, which wants a connection meanwhile.
     r     each caller: where it is, what it was told and how often
     c     each connection: who has it, what the server has still to do (srv),
           what it has answered and nobody has read (ans), the KILL for it, how
           many went out for this batch and behind how many answers the first
           (kills, from), how many nobody waits for any more, before they go out
           (dials) and on their way (stale), and whether one of these is of an
           earlier use of the connection (old)
     q     who waits for a connection, in the order they came
     left  how much may still go wrong, and how often Q may be asked
   What the client does between two events is one step: Dart runs it to its end
   before it looks at a socket or a timer.
   Tells: the server gives each statement that it stops an error, as a MySQL
   does. A MariaDB may also answer that it has found nothing ("cut"), and the
   client sees rows, no more. *)
CONSTANTS Reads, Conns, Max, Share, Losses, Odds, Errors, Gones, Asks, Tells
VARIABLE s
W == 0          \* the transaction
P == 99         \* the PING behind a batch
Q == 98         \* how many the server's limit has hit, asked behind that
Callers == Reads \cup {W}

Free == [st |-> "none", open |-> FALSE, lent |-> FALSE, mode |-> "-", by |-> P,
         line |-> <<>>, got |-> <<>>, srv |-> <<>>, ans |-> <<>>, again |-> <<>>,
         kill |-> "-", at |-> 0, kills |-> 0, from |-> 0, may |-> FALSE,
         dials |-> 0, stale |-> 0, old |-> FALSE, sig |-> FALSE, asks |-> FALSE]
Init ==
    s = [r |-> [i \in Callers |-> [st |-> "new", told |-> "-", n |-> 0,
                                   gone |-> FALSE, solo |-> i = W]],
         c |-> [k \in Conns |-> Free], q |-> <<>>,
         left |-> [loss |-> Losses, odd |-> Odds, err |-> Errors, gone |-> Gones,
                   ask |-> Asks],
         bad |-> {}]

Range(line) == {line[n] : n \in DOMAIN line}
Without(line, set) == SelectSeq(line, LAMBDA i : i \notin set)
Least(set) == CHOOSE k \in set : \A other \in set : k <= other
Tell(t, i, what) == [t EXCEPT !.r[i].st = "told", !.r[i].told = what, !.r[i].n = @ + 1,
                              !.q = Without(@, {i})]
Note(t, what, if) == IF if THEN [t EXCEPT !.bad = @ \cup {what}] ELSE t
Unread(t, k) == t.c[k].open /\ (t.c[k].srv # <<>> \/ t.c[k].ans # <<>>)
Closed(t, k) == [t EXCEPT !.c[k] = [@ EXCEPT !.open = FALSE, !.srv = <<>>, !.ans = <<>>,
                                    !.dials = 0, !.stale = 0, !.sig = FALSE]]

-----------------------------------------------------------------------------
\* The pool.
Opening(t, i) == \E k \in Conns : t.c[k].st = "opening" /\ t.c[k].by = i
Live(t) == Cardinality({k \in Conns :
              \/ t.c[k].st = "opening"                           \* opening fence
              \/ t.c[k].open})
Give(t, k, i) ==
    [t EXCEPT !.c[k] = [@ EXCEPT !.st = "used", !.mode = "given", !.by = i],
              !.q = Without(@, {i})]
\* MySQLConnectionPool._releaseConnection, _returnConnection.
Back(t, k) ==
    LET u == Note(Note(t, "twice", ~t.c[k].lent), "unread", Unread(t,k))
        waits == SelectSeq(t.q, LAMBDA i : ~Opening(t,i))
        clean == [Free EXCEPT !.st = "idle", !.open = TRUE, !.stale = t.c[k].stale,
                                !.dials = t.c[k].dials, !.kill = t.c[k].kill,
                                !.old = t.c[k].kill # "-" \/ t.c[k].stale + t.c[k].dials > 0]
    IN IF ~t.c[k].open THEN [u EXCEPT !.c[k] = Free]
       ELSE IF waits # <<>>
       THEN Give([u EXCEPT !.c[k] = [clean EXCEPT !.lent = TRUE]], k, Head(waits))
       ELSE [u EXCEPT !.c[k] = clean]
\* MySqlDriver._handOn: the next that has to run once more, or the pool.
HandOn(t, k) ==
    LET next == SelectSeq(t.c[k].again, LAMBDA i :
                   t.r[i].st = "again")                          \* left fence
        u == [t EXCEPT !.c[k] = [@ EXCEPT !.again = <<>>, !.mode = "-"]]
    IN IF next = <<>> THEN Back(u, k)
       ELSE IF t.c[k].open
       THEN Give(Note([u EXCEPT !.c[k].again = Tail(next)], "unread", Unread(t,k)),
                 k, Head(next))
       ELSE Back([u EXCEPT
                    !.r = [i \in Callers |-> IF i \in Range(next)
                             THEN [u.r[i] EXCEPT !.st = "queue", !.solo = TRUE] ELSE u.r[i]],
                    !.q = @ \o next], k)

\* _withConnection: one that is ready is taken at once, and alone.
Ask(i) ==
    /\ s.r[i].st = "new"
    \* The reads are alike: that they come by their numbers loses nothing.
    /\ i = W \/ \A j \in Reads : j < i => s.r[j].st # "new"
    /\ LET idle == {k \in Conns : s.c[k].st = "idle"}
           t == [s EXCEPT !.r[i].st = "queue"] IN
       s' = IF idle = {} THEN [t EXCEPT !.q = Append(@, i)]
            ELSE Give([t EXCEPT !.r[i].solo = TRUE, !.c[Least(idle)].lent = TRUE],
                      Least(idle), i)
\* _getFreeConnection, _wakeNextWaiter: while there is room.
Open ==
    LET waits == SelectSeq(s.q, LAMBDA i : ~Opening(s,i))
        free == {k \in Conns : s.c[k].st = "none"} IN
    /\ waits # <<>> /\ free # {} /\ Live(s) < Max
    /\ s' = [s EXCEPT !.c[Least(free)] = [@ EXCEPT !.st = "opening", !.by = Head(waits)]]
\* _whenFree: who went along with others meanwhile, or gave up, gives it back.
Opened(k) ==
    /\ s.c[k].st = "opening"
    /\ LET t == [s EXCEPT !.c[k] = [@ EXCEPT !.st = "used", !.open = TRUE, !.lent = TRUE]]
       IN s' = IF s.c[k].by # P /\ s.r[s.c[k].by].st = "queue"   \* over fence
               THEN Give(t, k, s.c[k].by) ELSE Back(t, k)
OpenFails(k) ==
    /\ s.c[k].st = "opening" /\ s.left.loss > 0
    /\ LET t == [s EXCEPT !.c[k] = Free, !.left.loss = @ - 1]  i == s.c[k].by IN
       s' = IF i # P /\ s.r[i].st = "queue" THEN Tell(t, i, "unreachable") ELSE t
\* _watchWaits, after DB_CONNECT_TIMEOUT. _whenFree: one whose time is up leaves
\* once whoever gave it that time cancels it.
WaitOver(i) ==
    /\ s.r[i].st = "queue"
    /\ \/ s' = Tell(s, i, "exhausted")
       \/ s.r[i].gone /\ s' = Tell(s, i, "cancelled")

-----------------------------------------------------------------------------
\* What goes out. The caller is asked first whether it still wants it.
Alone(t, k, i) ==
    Note([t EXCEPT !.r[i].st = "alone",
                   !.c[k] = [@ EXCEPT !.mode = "alone", !.srv = <<i>>]],
         "late", t.r[i].gone \/ t.r[i].st = "told")
\* _goTogether: mates, in the order they came. Those whose statement is not
\* prepared here stay behind, which can be any. A connection that is being
\* opened for one of them is for nobody then: the wait for it is over, and one
\* that has to wait again waits anew.
Together(t, k, line) ==
    [t EXCEPT
       !.r = [i \in Callers |-> IF i \in Range(line) THEN [t.r[i] EXCEPT !.st = "sent"]
                                ELSE t.r[i]],
       !.q = Without(@, Range(line)),
       !.c = [m \in Conns |->
                IF m = k THEN [t.c[k] EXCEPT !.mode = "batch", !.line = line,
                                             !.srv = Append(line, P)]
                ELSE IF t.c[m].st = "opening" /\ t.c[m].by \in Range(line)
                THEN [t.c[m] EXCEPT !.by = P] ELSE t.c[m]],
       !.bad = @ \cup (IF \E i \in Range(line) : t.r[i].gone THEN {"late"} ELSE {})]
\* The driver asks each mate, inside the step that puts the batch together,
\* whether its work is still wanted. When its time is up that look is the first
\* to notice: it cancels the work, and the listener of that ends the wait of the
\* mate, which is one of another caller (CancellationToken.throwIfCancelled;
\* "wait.cancelled" in _whenFree). Behind the look the driver ends the wait with
\* what the look threw ("joins"), unless it is over by then. A wait that is
\* ended twice throws, and the batch is left as it is: never sent, and its
\* connection never given back.
Notices(t, j) == IF t.r[j].st = "queue" THEN Tell(t, j, "cancelled") ELSE t
Joins(t, j) == IF t.r[j].st = "told"                             \* joins fence
               THEN t ELSE Tell(t, j, "cancelled")
RECURSIVE Refuse(_,_)
Refuse(t, set) == IF set = {} THEN t
                  ELSE LET i == Least(set) IN
                       Refuse(Joins(Notices(t,i),i), set \ {i})
Use(k) ==
    /\ s.c[k].mode = "given"
    /\ LET i == s.c[k].by  t == [s EXCEPT !.c[k].by = i] IN
       IF s.r[i].gone                                            \* gone fence
       THEN s' = HandOn(Tell(t, i, "cancelled"), k)
       ELSE \/ s' = Alone(t, k, i)
            \/ /\ ~s.r[i].solo
               /\ \E some \in SUBSET {j \in Reads : s.r[j].st = "queue" /\ ~s.r[j].solo /\ j # i} :
                  LET wants == {j \in some : ~s.r[j].gone}        \* mate fence
                      mates == SelectSeq(s.q, LAMBDA j : j \in wants)
                      u == Refuse(t, some \ wants) IN
                  /\ some # {} /\ Cardinality(wants) < Share
                  /\ s' = IF mates = <<>> THEN Alone(u, k, i)
                          ELSE Together(u, k, <<i>> \o mates)

-----------------------------------------------------------------------------
\* The server takes one after the other. A statement that it was asked to stop
\* may end all the same.
Serve(k) ==
    /\ s.c[k].srv # <<>>
    /\ LET i == Head(s.c[k].srv)
           did(what) == [s EXCEPT !.c[k] = [@ EXCEPT !.srv = Tail(@), !.sig = FALSE,
                                            !.ans = Append(@, <<i,what>>)]] IN
       \/ s' = did("rows")
       \/ i # P /\ s.c[k].sig /\ s' = did("killed")
       \/ i \in Callers /\ s.c[k].sig /\ ~Tells /\ s' = did("cut")
       \/ i \in Callers /\ s.left.err > 0
          /\ s' = [did("error") EXCEPT !.left.err = @ - 1]
\* Something in between gives one answer too many, or too few.
Odd(k) ==
    /\ s.c[k].mode = "batch" /\ s.c[k].srv # <<>> /\ Head(s.c[k].srv) \in Callers
    /\ s.left.odd > 0
    /\ LET t == [s EXCEPT !.left.odd = @ - 1] IN
       \/ s' = [t EXCEPT !.c[k].ans = Append(@, <<Head(s.c[k].srv),"rows">>)]
       \/ s' = [t EXCEPT !.c[k].srv = Tail(@)]

\* The connection may be used by another once no KILL is on its way to it.
AfterKill(t, k) ==
    HandOn(IF t.c[k].may                                         \* may fence
           THEN Closed(t, k) ELSE t, k)
Over(t, k) ==
    LET u == [t EXCEPT !.c[k] = [@ EXCEPT !.mode = "kept", !.line = <<>>, !.got = <<>>,
                                          !.kills = 0, !.from = 0, !.asks = FALSE]] IN
    IF t.c[k].kill # "-"                                         \* wait fence
    THEN u ELSE AfterKill(u, k)
\* ReadBatch.fail, _forceClose: nobody gets anything. While the question is open
\* the batch has ended but for that: this would end it a second time.
Fail(t, k) ==
    LET lost == {i \in Range(t.c[k].line) : t.r[i].st = "sent"} IN
    Over(Closed(Note([t EXCEPT !.r = [i \in Callers |-> IF i \in lost
                   THEN [t.r[i] EXCEPT !.st = "told", !.told = "unreachable", !.n = @ + 1]
                   ELSE t.r[i]]], "ends", t.c[k].asks), k), k)
\* _SentReads.undone: the n-th has to run once more. An error that came behind
\* the first KILL may be what that did; so may rows, unless there is an error of
\* a stopped statement for each KILL, or the server never stops without one.
AreTold(t, k) ==
    \/ Tells
    \/ LET errors == {n \in DOMAIN t.c[k].got :
                        n > t.c[k].from /\ t.c[k].got[n][2] = "killed"}
       IN Cardinality(errors) >= t.c[k].kills                    \* count fence
Undone(t, k, n) ==
    /\ t.c[k].kills > 0
    /\ n > t.c[k].from                                           \* place fence
    /\ \/ t.c[k].got[n][2] \in {"killed", "error"}               \* error fence
       \/ ~AreTold(t, k)                                         \* cut fence
\* ReadBatch._finish, and `ended` of _goTogether: all at once.
Result(t, k, i, n) ==
    IF t.r[i].st = "told"                                        \* once fence
    THEN t.r[i]
    ELSE IF Undone(t, k, n)
    THEN [t.r[i] EXCEPT !.st = "again", !.solo = TRUE]
    ELSE [t.r[i] EXCEPT !.st = "told", !.told = t.c[k].got[n][2], !.n = @ + 1]
Ended(t, k) ==
    LET line == t.c[k].line  got == t.c[k].got
        place(i) == CHOOSE n \in DOMAIN line : line[n] = i
        r == [i \in Callers |-> IF i \in Range(line) THEN Result(t,k,i,place(i))
                                ELSE t.r[i]]
        wrong == \E n \in DOMAIN line : /\ r[line[n]].told = "rows" /\ got[n][1] # line[n]
    IN Over(Note([t EXCEPT !.r = r,
                           !.c[k].again = SelectSeq(line, LAMBDA i : r[i].st = "again")],
                 "rows", wrong), k)
Read(k) ==
    /\ s.c[k].ans # <<>>
    /\ LET a == Head(s.c[k].ans)  line == s.c[k].line
           t == [s EXCEPT !.c[k].ans = Tail(@)] IN
       IF s.c[k].mode = "alone"
       THEN s' = HandOn(Note(Tell(t, s.c[k].by, a[2]), "rows", a[1] # s.c[k].by), k)
       ELSE IF s.c[k].asks
       THEN s' = Ended(t, k)
       ELSE IF Len(s.c[k].got) < Len(line)
       THEN s' = IF a[1] = P THEN Fail(t, k) ELSE [t EXCEPT !.c[k].got = Append(@, a)]
       ELSE IF a[1] # P                                          \* ping fence
       THEN s' = Fail(t, k)
       ELSE \/ s' = Ended(t, k)
            \* ReadBatch._end: when one took as long as the server's limit, or
            \* all of them up to one that has found nothing.
            \/ /\ s.left.ask > 0
               /\ s' = [t EXCEPT !.c[k] = [@ EXCEPT !.srv = <<Q>>, !.asks = TRUE],
                                 !.left.ask = @ - 1]
\* _LimitCheck: no answer to that. All the others are there.
AskLate(k) == s.c[k].asks /\ s' = Ended(Closed(s, k), k)

-----------------------------------------------------------------------------
\* _lookAtSent, _stop: once for each place in the line.
Look(k) ==
    LET turn == Len(s.c[k].got) + 1 IN
    /\ s.c[k].mode = "batch" /\ turn <= Len(s.c[k].line)
    /\ s.c[k].kill = "-" /\ s.c[k].at < turn
    /\ s' = [s EXCEPT !.c[k] = [@ EXCEPT !.kill = "dial", !.at = turn]]
Stopped(t, k) ==
    LET u == [t EXCEPT !.c[k].kill = "-"] IN
    IF t.c[k].mode # "batch"                                     \* under fence
    THEN AfterKill(u, k) ELSE u
\* The server does it. It hits what runs then, or nothing.
Hit(t, k) ==
    LET runs == t.c[k].srv # <<>> /\ Head(t.c[k].srv) # P IN
    Note([t EXCEPT !.c[k].sig = runs], "hit",
         runs /\ (t.c[k].mode # "batch" \/ t.c[k].old))
\* 1 when the KILL can still come to a session that is there.
Doubt(k, done) == IF s.c[k].open /\ s.c[k].kill # done THEN 1 ELSE 0
\* It goes out: `onSend`, which counts it for the batch.
GoesOut(t, k) ==
    IF t.c[k].mode # "batch" THEN t
    ELSE [t EXCEPT !.c[k] = [@ EXCEPT !.kills = @ + 1,
            !.from = IF t.c[k].kills = 0                         \* first fence
                     THEN Len(t.c[k].got) ELSE @]]
KillSent(k) == s.c[k].kill = "dial" /\ s' = GoesOut([s EXCEPT !.c[k].kill = "way"], k)
KillRuns(k) == s.c[k].kill = "way" /\ s' = Hit([s EXCEPT !.c[k].kill = "done"], k)
\* No connection for it, or _mayKill says no: it was not sent.
KillRefused(k) == s.c[k].kill = "dial" /\ s' = Stopped(s, k)
KillSeen(k) == s.c[k].kill = "done" /\ s' = Stopped(s, k)
\* Its own connection ends before it is answered (_Kill.unknown): it may still
\* come.
KillLost(k) ==
    /\ s.c[k].kill \in {"way","done"} /\ s.left.loss > 0
    /\ s' = Stopped([s EXCEPT !.left.loss = @ - 1,
                       !.c[k].stale = @ + Doubt(k, "done"),
                       !.c[k].may = TRUE], k)                    \* lost fence
\* _orderLimit has passed: it may still come, or even go out.
KillLate(k) ==
    /\ s.c[k].kill # "-"
    /\ s' = Stopped([s EXCEPT !.c[k] = [@ EXCEPT !.may = TRUE,
                       !.dials = IF s.c[k].kill = "dial" THEN @ + Doubt(k, "done") ELSE @,
                       !.stale = IF s.c[k].kill # "dial" THEN @ + Doubt(k, "done") ELSE @]], k)
StaleSent(k) ==
    /\ s.c[k].dials > 0
    /\ s' = GoesOut([s EXCEPT !.c[k] = [@ EXCEPT !.dials = @ - 1, !.stale = @ + 1]], k)
StaleRuns(k) == s.c[k].stale > 0 /\ s' = Hit([s EXCEPT !.c[k].stale = @ - 1], k)

-----------------------------------------------------------------------------
\* The work of the caller is given up. Either somebody cancels it: then one that
\* waits for a connection is told at once ("wait.cancelled" in _whenFree). Or
\* the time that it was given is up (CancellationToken.expireIn), and nobody has
\* noticed: whoever looks at it next does, the one that gave it that time
\* (WaitOver) or a step of the driver for another caller (Notices).
Gone(i) ==
    /\ s.r[i].st \in {"new","queue","sent","again"} /\ ~s.r[i].gone /\ s.left.gone > 0
    /\ LET t == [s EXCEPT !.r[i].gone = TRUE, !.left.gone = @ - 1] IN
       \/ s' = t
       \/ s.r[i].st = "queue" /\ s' = Tell(t, i, "cancelled")
\* Its time is up: ReadBatch._tellLate; _SharedRead.next.
Late(i) ==
    /\ s.r[i].st \in {"sent","again"}                            \* time fence
    /\ s' = Tell(s, i, "timeout")
\* One alone is stopped, and its answer read, or its connection is closed.
LateAlone(k) ==
    /\ s.c[k].mode = "alone"
    /\ LET t == Tell(s, s.c[k].by, "timeout") IN
       \/ s' = HandOn(Closed(t, k), k)
       \/ s' = HandOn([t EXCEPT !.c[k] = [@ EXCEPT !.srv = <<>>, !.ans = <<>>, !.sig = FALSE]], k)
\* ReadBatch._tooLate: nobody waits any more, and the grace is over. An open
\* question has its own time (TimeLimit.settling).
Grace(k) ==
    /\ s.c[k].mode = "batch" /\ \A i \in Range(s.c[k].line) : s.r[i].st = "told"
    /\ TRUE                                                      \* grace fence
    /\ ~s.c[k].asks                                              \* settling fence
    /\ s' = Fail(s, k)
\* The connection ends, wherever it is.
Lost(k) ==
    /\ s.c[k].open /\ s.left.loss > 0
    /\ LET t == [s EXCEPT !.left.loss = @ - 1] IN
       s' = CASE s.c[k].asks -> Ended(Closed(t, k), k)
              [] s.c[k].mode = "batch" /\ ~s.c[k].asks -> Fail(t, k)
              [] s.c[k].mode = "alone" ->
                    HandOn(Tell(Closed(t, k), s.c[k].by, "unreachable"), k)
              [] s.c[k].mode = "kept" -> Closed(t, k)
              [] OTHER -> [t EXCEPT !.c[k] = Free]

Client ==
    \/ Open
    \/ \E i \in Callers : WaitOver(i) \/ Late(i)
    \/ \E k \in Conns : Opened(k) \/ OpenFails(k) \/ Read(k) \/ KillSeen(k)
                        \/ KillLate(k) \/ LateAlone(k) \/ Grace(k) \/ AskLate(k)
Others ==
    \/ \E i \in Callers : Ask(i) \/ Gone(i)
    \/ \E k \in Conns : Serve(k) \/ Odd(k) \/ Look(k) \/ KillSent(k) \/ KillRuns(k)
                        \/ KillRefused(k) \/ KillLost(k) \/ StaleSent(k)
                        \/ StaleRuns(k) \/ Lost(k)
\* A connection is used before anything else happens.
Given == \E k \in Conns : s.c[k].mode = "given"
Over_ == \A i \in Callers : s.r[i].st = "told"
Next ==
    \/ Given /\ \E k \in Conns : Use(k)
    \/ ~Given /\ (Client \/ Others)
    \/ Over_ /\ ~Given /\ UNCHANGED s
Spec == Init /\ [][Next]_s /\ WF_s((Given /\ \E k \in Conns : Use(k)) \/ (~Given /\ Client))

-----------------------------------------------------------------------------
\* Each its own rows; and one word, once.
OwnRows == "rows" \notin s.bad
ToldOnce == \A i \in Callers : s.r[i].n = (IF s.r[i].st = "told" THEN 1 ELSE 0)
\* A KILL stops nobody but a read of the batch it was for.
NextUserSafe == "hit" \notin s.bad
\* Nobody hears that the read was stopped for others, nor gets an empty answer
\* because of it.
NoForeignStop == \A i \in Callers : s.r[i].told # "killed"
NothingCut == \A i \in Callers : s.r[i].told # "cut"
NoStaleSend == "late" \notin s.bad
BackOnce == "twice" \notin s.bad
EndsOnce == "ends" \notin s.bad
NothingUnread == "unread" \notin s.bad
AtMost == Live(s) <= Max
Heard == \A i \in Callers : s.r[i].st # "new" ~> s.r[i].st = "told"
ComesBack == \A k \in Conns : s.c[k].lent ~> ~s.c[k].lent
=============================================================================
