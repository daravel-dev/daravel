--------------------------- MODULE RecoveryTrace ---------------------------
EXTENDS Recovery, TraceData, TLC

(* Whether a recorded run of the client is one of Recovery.tla. Seen is what
   goes over the client's sockets, what the story does, and what the callers are
   told. Not seen is what the server does, and what the client only thinks.
     pos     how much of the run has been
     z       the client has read ReadyForQuery, and does what follows of it
     fresh   the next statement goes out on another connection than the last
     handed  the cancel has been given to the server *)
VARIABLES pos, z, fresh, handed

TraceInit ==
    /\ Init /\ c.job = Job /\ c.sp = Savepoint /\ s.kept = KeptAtFirst
    /\ pos = 0 /\ z = FALSE /\ fresh = FALSE /\ handed = FALSE

Sends == s.srv # "sent" /\ s'.srv = "sent"
Closes == c.pc = "back" /\ (s.open \/ c.spent)
Resets == s.dirty /\ ~c.withdrawn

Unseen ==
    /\ \/ Arrive \/ Front \/ Bind \/ Execute \/ Sync \/ Die \/ LateRun
       \/ handed /\ Pass
       \/ TimeUp \/ Dial \/ Returns \/ Retry \/ Back
       \/ Dispatch /\ k'.at # "sent"
       \/ Checkout /\ ~Resets
       \/ z /\ Ready /\ ~Sends
    /\ z' = (z /\ s.wire = s'.wire)
    /\ fresh' = (fresh \/ Closes)
    /\ UNCHANGED handed

\* Its front was prepared before (kept), or is with this message (new).
Sent(e) ==
    /\ Send \/ (z /\ Ready)
    /\ Sends
    /\ \E front \in {s'.m.front} \cup (IF s'.m.front = "kept" THEN {"new"} ELSE {}) :
          e = <<"send", i, s'.m.op, front, s'.m.kept, s'.m.begins, s'.m.sets, fresh>>
    /\ z' = FALSE /\ fresh' = FALSE /\ UNCHANGED handed
Heeds(e) ==
    /\ \/ e = <<"read","Z">> /\ c.pc = "wait" /\ s.wire = <<"Z">> /\ ~z
          /\ z' = TRUE /\ UNCHANGED vars
       \/ e = <<"read","F">> /\ Fatal /\ UNCHANGED z
       \* The word of a pooler that has lost the server.
       \/ e = <<"read","P">> /\ c.pc = "wait" /\ Cut /\ UNCHANGED z
       \/ /\ Read /\ e = <<"read", Head(s.wire)>> /\ UNCHANGED z
    /\ UNCHANGED <<fresh,handed>>
Handed(e) ==
    /\ e = <<"handed">> /\ handed' = TRUE /\ UNCHANGED <<vars,z,fresh>>
Rest(e) ==
    /\ \/ e = <<"end">> /\ Cut
       \/ e = <<"shut">> /\ (CancelFails \/ Limit \/ (Closes /\ Back))
       \/ e = <<"cancel">> /\ Dispatch /\ k'.at = "sent"
       \* Also when its connection is no more.
       \/ e = <<"cancelEnd">> /\ (CancelEnds \/ (k.at = "-" /\ UNCHANGED vars))
       \/ e = <<"reset">> /\ Resets /\ Checkout
       \/ e = <<"alter">> /\ Alter
       \/ e = <<"set">> /\ Setting
       \/ e = <<"gone">> /\ Withdraw
       \/ Tell /\ e = <<"told", i, c.result>>
       \/ c.pc = "done" /\ e = <<"saved", h.saved["A"], h.saved["B"]>> /\ UNCHANGED vars
    /\ z' = FALSE
    /\ fresh' = (fresh \/ Closes)
    /\ handed' = (handed /\ e # <<"cancel">>)

TraceNext ==
    /\ pos < Len(Trace)
    /\ \/ Unseen /\ UNCHANGED pos
       \/ /\ pos' = pos + 1
          /\ LET e == Trace[pos+1] IN Sent(e) \/ Heeds(e) \/ Handed(e) \/ Rest(e)
    \* Check the complete step against the model's own as well.
    /\ [Next]_vars

\* TLC visits every reachable prefix. A stuck branch is not a verdict.
Progress == PrintT(<<"prefix", pos>>)
=============================================================================
