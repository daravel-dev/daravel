---------------------------- MODULE ReadsTrace ----------------------------
EXTENDS Reads, TraceData, TLC

(* Whether a recorded run of the client is one of Reads.tla. Seen is what goes
   over the one connection that the reads share, the cancels for others, and
   what the callers are told.
     pos     how much of the run has been
     handed  the cancel has been given to the server
     heard   the reads whose callers were told *)
VARIABLES pos, handed, heard

TraceInit == Init /\ pos = 0 /\ handed = FALSE /\ heard = {}

Unseen ==
    /\ \/ \E i \in Reads : Come(i) \/ Other(i) \/ Late(i) \/ LateAgain(i)
       \/ Serve \/ Leave
       \/ Flush /\ line' = <<>>
       \/ handed /\ Pass
    /\ UNCHANGED <<handed,heard>>
Observe(e) ==
    /\ \/ \* All that is written at once.
          /\ line = <<>> /\ (Flush \/ End \/ \E i \in Reads : Again(i))
          /\ line' # <<>> /\ e = <<"send", line'>>
       \/ Read /\ e = <<"read", Head(line), Head(ans)[2]>>
       \/ e = <<"cancel">> /\ Hold
       \/ e = <<"handed">> /\ UNCHANGED vars
       \* Also when the connection is no more.
       \/ e = <<"cancelEnd">> /\ (SeeEnd \/ (x.mode = "closed" /\ UNCHANGED vars))
       \/ e = <<"end">> /\ Lost(FALSE)
       \/ e = <<"closed">> /\ End /\ x'.mode = "closed"
       \/ \E i \in In("told") \ heard : e = <<"told", i, r[i].told>> /\ UNCHANGED vars
    /\ handed' = ((handed \/ e = <<"handed">>) /\ e # <<"cancel">>)
    /\ heard' = IF e[1] = "told" THEN heard \cup {e[2]} ELSE heard

TraceNext ==
    /\ pos < Len(Trace)
    /\ \/ Unseen /\ UNCHANGED pos
       \/ pos' = pos + 1 /\ Observe(Trace[pos+1])
    \* Check the complete step against the model's own as well.
    /\ [Next]_vars

\* TLC visits every reachable prefix. A stuck branch is not a verdict.
Progress == PrintT(<<"prefix", pos>>)
=============================================================================
