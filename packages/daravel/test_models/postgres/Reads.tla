-------------------------------- MODULE Reads --------------------------------
EXTENDS Naturals, Sequences, FiniteSets

(* Short reads that share one connection, and W, which has it after them.
     r     each read: where it is, how often it was sent here
     line  those sent and not answered, as the client has them in mind
     srv   those that the server has not come to the end of
     ans   what the server has answered and the client has not read
     x     the connection, and the cancels for others: the one that the client
           waits for (cur), and how many it waits for no more (old) *)
CONSTANT Reads
VARIABLES r, line, srv, ans, x, bad
vars == <<r, line, srv, ans, x, bad>>

W == 0
Init ==
    /\ r = [i \in Reads |-> [st |-> "new", runs |-> 0, most |-> 0, dropped |-> FALSE,
                             stopped |-> FALSE, late |-> FALSE, told |-> "-"]]
    /\ line = <<>> /\ srv = <<>> /\ ans = <<>>
    /\ x = [mode |-> "line", cur |-> "-", old |-> 0, under |-> 0, spent |-> FALSE,
            may |-> FALSE, sig |-> FALSE]
    /\ bad = {}

In(state) == {i \in Reads : r[i].st = state}
Told(i,what) == [r[i] EXCEPT !.st = "told", !.told = what]
Max(a,b) == IF a > b THEN a ELSE b
\* _takeNoMore: what was not sent goes to another connection.
Elsewhere(f) == [i \in Reads |-> IF f[i].st = "wait" THEN [f[i] EXCEPT !.st = "other"] ELSE f[i]]

Come(i) ==
    /\ r[i].st = "new" /\ x.mode = "line"
    /\ r' = [r EXCEPT ![i].st = "wait"] /\ UNCHANGED <<line,srv,ans,x,bad>>

\* _sendReads: once all of those before them are answered.
RECURSIVE InOrder(_)
InOrder(set) ==
    IF set = {} THEN <<>>
    ELSE LET i == CHOOSE j \in set : \A other \in set : j <= other
         IN <<i>> \o InOrder(set \ {i})
Flush ==
    /\ x.mode = "line" /\ line = <<>> /\ In("wait") # {}
    /\ IF x.spent THEN r' = Elsewhere(r) /\ UNCHANGED <<line,srv>>
       ELSE /\ line' = InOrder(In("wait")) /\ srv' = srv \o line'
            /\ r' = [i \in Reads |-> IF r[i].st = "wait"
                       THEN [r[i] EXCEPT !.st = "sent", !.runs = 1] ELSE r[i]]
    /\ UNCHANGED <<ans,x,bad>>

\* The server: one after the other, each with an answer of its own.
Serve ==
    /\ srv # <<>>
    /\ \E w \in {"rows"} \cup (IF x.sig THEN {"57014"} ELSE {}) :
          ans' = Append(ans, <<Head(srv),w>>)
    /\ srv' = Tail(srv) /\ x' = [x EXCEPT !.sig = FALSE]
    /\ UNCHANGED <<r,line,bad>>

\* _readsHeldUp: the first takes long, others are behind it, and elsewhere
\* statements end sooner. The server is asked once for each, and for one at a
\* time.
Hold ==
    /\ x.mode = "line" /\ Len(line) > 1 /\ x.cur = "-" /\ ~r[Head(line)].stopped
    /\ r' = [Elsewhere(r) EXCEPT ![Head(line)].stopped = TRUE]
    /\ x' = [x EXCEPT !.cur = "way", !.under = @ + 1, !.may = TRUE,
                      !.spent = TRUE]                            \* spent fence
    /\ UNCHANGED <<line,srv,ans,bad>>
\* It hits what the server runs when it comes, or nothing.
Hits ==
    /\ x' = [IF x.cur = "way" THEN [x EXCEPT !.cur = "passed"]
             ELSE [x EXCEPT !.old = @ - 1] EXCEPT !.sig = srv # <<>>]
    /\ bad' = IF srv # <<>> /\ Head(srv) = W THEN bad \cup {"hit"} ELSE bad
Pass ==
    /\ x.cur = "way" \/ x.old > 0
    /\ Hits /\ UNCHANGED <<r,line,srv,ans>>
SeeEnd ==
    /\ x.cur = "passed" /\ x' = [x EXCEPT !.cur = "-", !.under = @ - 1]
    /\ UNCHANGED <<r,line,srv,ans,bad>>
\* After DB_CONNECT_TIMEOUT nobody waits for it any more.
Leave ==
    /\ x.cur = "way" /\ x' = [x EXCEPT !.cur = "-", !.old = @ + 1]
    /\ UNCHANGED <<r,line,srv,ans,bad>>

\* _readFinished, and _onceMore for one that was stopped: it may as well have
\* been for one before it.
Stopped(i) ==
    LET most == IF r[i].most = 0 THEN Max(3, 1 + x.under) ELSE r[i].most IN
    IF ~x.may THEN Told(i,"57014")
    ELSE IF r[i].runs >= most THEN Told(i,"57014")               \* runs fence
    ELSE [r[i] EXCEPT !.st = "again", !.most = most]
Read ==
    /\ line # <<>> /\ ans # <<>>
    /\ LET i == Head(line)  id == Head(ans)[1]  w == Head(ans)[2] IN
       /\ bad' = IF id # i THEN bad \cup {"rows"} ELSE bad
       /\ r' = IF i = W \/ r[i].dropped THEN r
               ELSE [r EXCEPT ![i] = IF w = "rows" THEN Told(i,"rows") ELSE Stopped(i)]
    /\ line' = Tail(line) /\ ans' = Tail(ans) /\ UNCHANGED <<srv,x>>

\* PgWireConnection.again: alone, here, once nothing else is on its way. It
\* waits for that cancel, but not for long.
Again(i) ==
    /\ r[i].st = "again" /\ x.mode \in {"line","alone"}
    /\ line = <<>> /\ In("wait") = {}
    /\ ~r[i].late                                                \* time fence
    /\ line' = <<i>> /\ srv' = Append(srv,i)
    /\ r' = [r EXCEPT ![i].st = "sent", ![i].runs = @ + 1]
    /\ x' = [x EXCEPT !.mode = "alone", !.may = @ /\ x.under > 0] \* may fence
    /\ bad' = IF r[i].late THEN bad \cup {"late"} ELSE bad
    /\ UNCHANGED ans
\* On another connection, alone.
Other(i) ==
    /\ r[i].st = "other"
    /\ \E what \in {"rows","unreachable"} : r' = [r EXCEPT ![i] = Told(i,what)]
    /\ UNCHANGED <<line,srv,ans,x,bad>>

\* Its time is up. In a line only the caller is told: a cancel could hit one
\* behind it. (One that is alone is cancelled as in Recovery.tla.)
Late(i) ==
    /\ r[i].st \in {"wait","sent","again","other"} /\ ~r[i].late
    /\ r' = [Elsewhere(r) EXCEPT ![i] =
             IF r[i].st = "again" THEN [r[i] EXCEPT !.late = TRUE]
             ELSE [Told(i,"timeout") EXCEPT !.late = TRUE, !.dropped = r[i].st = "sent"]]
    /\ line' = IF r[i].st = "sent" /\ FALSE                      \* place fence
               THEN SelectSeq(line, LAMBDA j : j # i) ELSE line
    /\ UNCHANGED <<srv,ans,x,bad>>
LateAgain(i) ==
    /\ r[i].st = "again" /\ r[i].late
    /\ r' = [r EXCEPT ![i] = Told(i,"timeout")] /\ UNCHANGED <<line,srv,ans,x,bad>>

\* _readsLost. A connection that just ends proves nothing, and to a read it is
\* an outage. After the last word of the server (57P01) those run elsewhere that
\* it had not bound: all but the first.
Lost(last) ==
    /\ x.mode \in {"line","alone"} /\ (last => ans = <<>>)
    /\ r' = [i \in Reads |->
             IF r[i].st = "sent"
             THEN IF last /\ srv # <<>> /\ i # Head(srv)
                  THEN [r[i] EXCEPT !.st = "other"] ELSE Told(i,"unreachable")
             ELSE IF r[i].st \in {"wait","again"} THEN [r[i] EXCEPT !.st = "other"]
             ELSE r[i]]
    /\ x' = [x EXCEPT !.mode = "closed", !.cur = "-", !.old = 0, !.sig = FALSE]
    /\ line' = <<>> /\ srv' = <<>> /\ ans' = <<>> /\ UNCHANGED bad
\* _givenUp: the server says nothing for too long to one that was told.
Close == line # <<>> /\ Head(line) # W /\ r[Head(line)].dropped /\ Lost(FALSE)

\* PgWirePool.leave, once it is quiet; giveBack.
End ==
    /\ x.mode \in {"line","alone"}
    /\ In("wait") \cup In("again") = {} /\ \A i \in In("sent") : r[i].dropped
    /\ line = <<>>                                               \* quiet fence
    /\ \E i \in Reads : r[i].st # "new"
    /\ IF x.spent THEN x' = [x EXCEPT !.mode = "closed", !.cur = "-", !.old = 0]
                       /\ UNCHANGED <<line,srv>>
       ELSE x' = [x EXCEPT !.mode = "given"] /\ line' = <<W>> /\ srv' = Append(srv,W)
    /\ UNCHANGED <<r,ans,bad>>

Client ==
    \/ Flush \/ Hold \/ SeeEnd \/ Leave \/ Read \/ End \/ Close
    \/ \E i \in Reads : Again(i) \/ Other(i) \/ Late(i) \/ LateAgain(i)
Next ==
    \/ Client \/ Serve \/ Pass \/ (\E i \in Reads : Come(i))
    \/ \E last \in BOOLEAN : Lost(last)
    \/ (x.mode \in {"given","closed"} /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars
    /\ WF_vars(Client) /\ WF_vars(End \/ Close)
    /\ \A i \in Reads : WF_vars(Late(i)) /\ WF_vars(LateAgain(i))

-----------------------------------------------------------------------------
NextUserSafe == "hit" \notin bad
OwnRows == "rows" \notin bad
NoStaleSend == "late" \notin bad
\* The cancel was ours: nobody hears of it.
NoForeignCancel == \A i \in Reads : r[i].told # "57014"
FewRuns == \A i \in Reads : r[i].runs <= Max(3,Cardinality(Reads))
Heard == \A i \in Reads : r[i].st = "wait" ~> r[i].st = "told"
=============================================================================
