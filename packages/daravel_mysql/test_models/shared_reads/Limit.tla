-------------------------------- MODULE Limit --------------------------------
EXTENDS Naturals, Sequences, FiniteSets

(* The server's own limit on a statement (max_statement_time), which a MariaDB
   may apply without an error, and the question that the driver asks for it
   behind the last answer of a batch. One session, and one batch after another.
     hits   how many statements of the session the limit has hit
     known  how many the driver knows of
     now    the time since the batch was sent
     srv    what the server has answered: "rows"; "nothing", which is no rows
            or a count of 0; an "error" of the read itself; and of one that the
            limit hit its error ("told"), the answer to nothing ("cut") or all
            of its rows, when it was done already ("whole")
     got    what the driver has read of that, when, and whether it doubts it
   The time goes on only while the server works. The driver reads an answer when
   it gets to it, which can be long after it came. *)
CONSTANTS Share, Batches, Limit, Near
VARIABLE s
None == 99      \* nobody knows how many
Hits == {"told","cut","whole"}
Errors == {"error","told"}
Nothing(a) == a \in {"nothing","cut"}

Fresh(left) == [st |-> "idle", n |-> 0, now |-> 0, srv |-> <<>>, got |-> <<>>,
                left |-> left, right |-> TRUE]
Init == s = [hits |-> 0, known |-> 0, b |-> Fresh(Batches), bad |-> {}]

Send(n) ==
    /\ s.b.st = "idle" /\ s.b.left > 0
    /\ s' = [s EXCEPT !.b = [Fresh(s.b.left - 1) EXCEPT !.st = "sent", !.n = n,
                                                        !.right = s.known = s.hits]]
\* The limit hits what takes as long as it, and that alone.
Serve ==
    /\ s.b.st = "sent" /\ Len(s.b.srv) < s.b.n
    /\ \E time \in 0..Limit, a \in {"rows","nothing","error"} \cup Hits :
         /\ a \in Hits => time = Limit
         /\ s' = [s EXCEPT !.b.now = @ + time, !.b.srv = Append(@, a),
                           !.hits = IF a \in Hits THEN @ + 1 ELSE @]
\* ReadBatch._answered. Several that are read at once have the time of all in
\* that of the first.
Read ==
    /\ s.b.st = "sent" /\ Len(s.b.got) < Len(s.b.srv)
    /\ LET n == Len(s.b.got) + 1
           a == s.b.srv[n]
           time == s.b.now - (IF n = 1 THEN 0 ELSE s.b.got[n-1].at)
           asks == \/ time >= Near \/ a = "told"
                   \/ /\ a \notin Errors /\ Nothing(a)
                      /\ s.b.now >= Near                          \* all fence
       IN s' = [s EXCEPT !.b.got = Append(@, [a |-> a, at |-> s.b.now, asks |-> asks,
                                              may |-> asks /\ a \notin Errors])]
Told(b) == Cardinality({n \in DOMAIN b.got : b.got[n].a = "told"})
\* What the callers get: their answers, or their reads run once more ([again]).
Ends(t, again, more) ==
    LET cut == \E n \in DOMAIN t.b.got : t.b.got[n].a = "cut" /\ n \notin again
        silent == \E n \in DOMAIN t.b.got : t.b.got[n].a \in {"cut","whole"}
    IN [t EXCEPT !.b = Fresh(@.left),
                 !.bad = @ \cup (IF cut THEN {"cut"} ELSE {})
                           \cup (IF again # {} /\ t.b.right /\ more # None /\ ~silent
                                 THEN {"again"} ELSE {})]
\* ReadBatch._end.
End ==
    /\ s.b.st = "sent" /\ Len(s.b.got) = s.b.n
    /\ s' = IF \E n \in DOMAIN s.b.got : s.b.got[n].asks
            THEN [s EXCEPT !.b.st = "asks"] ELSE Ends(s, {}, 0)
\* ReadBatch._settle: the limit has hit [more] since the question before.
Settle(t, more) ==
    Ends(t, {n \in DOMAIN t.b.got :
               /\ t.b.got[n].may
               /\ IF more = None THEN Nothing(t.b.got[n].a)       \* none fence
                  ELSE more > Told(t.b)}, more)                   \* more fence
\* _LimitCheck._end, with the count that the server gave, if any, after [time].
Counted(t, count, time) ==
    LET more == IF t.known = None THEN None                       \* before fence
                ELSE IF count = None \/ count < t.known THEN None
                ELSE count - t.known
    IN Settle([t EXCEPT !.known = IF time >= Near THEN None ELSE count], more)
\* The question is a statement as well: the limit may hit it, before it has
\* counted or after.
Question ==
    /\ s.b.st = "asks"
    /\ \/ \E time \in 0..Limit : s' = Counted(s, s.hits, time)
       \/ s' = [Counted(s, s.hits, Limit) EXCEPT !.hits = @ + 1]
       \/ s' = [Counted(s, None, Limit) EXCEPT !.hits = @ + 1]
\* _LimitCheck.fail: no answer. The next batch has a session of its own.
Lost ==
    /\ s.b.st = "asks"
    /\ s' = [Counted(s, None, 0) EXCEPT !.hits = 0, !.known = 0]
\* FLUSH STATUS sets the count back.
Flush ==
    /\ FALSE                                                      \* flush fence
    /\ s.b.st = "idle" /\ s.hits > 0 /\ s' = [s EXCEPT !.hits = 0]

Next ==
    \/ \E n \in 1..Share : Send(n)
    \/ Serve \/ Read \/ End \/ Question \/ Lost \/ Flush
    \/ s.b.st = "idle" /\ s.b.left = 0 /\ UNCHANGED s
Spec == Init /\ [][Next]_s

-----------------------------------------------------------------------------
\* Nobody gets the answer to nothing of a read that the limit has cut short.
LimitTold == "cut" \notin s.bad
\* While the driver knows the count, no read runs again unless the limit has hit
\* one of its batch without saying so.
NotAgain == "again" \notin s.bad
\* It never believes in more hits than there were: one that is new would be
\* taken for an old one.
NeverMore == s.known = None \/ s.known <= s.hits
=============================================================================
