-------------------------------- MODULE Bulk --------------------------------
(* The credits of one worker's bulk calls (RemoteCoordinatorChannel). Window
   and buffer 2 each, four calls, timeouts in any order. 0 on the port is the
   empty batch that asks how far the coordinator has come. *)
EXTENDS Naturals, FiniteSets, Sequences
VARIABLES next, waiting, pending, credit, timedOut, asked, port, replies, closed
vars == <<next,waiting,pending,credit,timedOut,asked,port,replies,closed>>
Init ==
  /\ next = 1 /\ waiting = <<>> /\ pending = {} /\ credit = 0
  /\ timedOut = 0 /\ asked = 0
  /\ port = <<>> /\ replies = <<>> /\ closed = FALSE
sendBulk ==
  LET send == credit < 2 /\ waiting = <<>> \* window fence
  IN /\ next <= 4 /\ ~closed /\ Len(waiting) < 2
     /\ next' = next+1
     /\ waiting' = IF send THEN waiting ELSE Append(waiting,next)
     /\ pending' = IF send THEN pending \cup {next} ELSE pending
     /\ credit' = IF send THEN credit+1 ELSE credit
     /\ port' = IF send THEN Append(port,next) ELSE port
     /\ UNCHANGED <<timedOut,asked,replies,closed>>
\* What waits in the buffer times out too.
giveUpBuffered ==
  /\ \E i \in 1..Len(waiting) :
      waiting' = SubSeq(waiting,1,i-1) \o SubSeq(waiting,i+1,Len(waiting))
  /\ UNCHANGED <<next,pending,credit,timedOut,asked,port,replies,closed>>
serve ==
  /\ port # <<>> /\ port' = Tail(port)
  /\ replies' = Append(replies, Head(port))
  /\ UNCHANGED <<next,waiting,pending,credit,timedOut,asked,closed>>
\* k credits come back: the calls that wait go out with them.
Free(k, left, out) ==
  LET m == IF Len(waiting) < k THEN Len(waiting) ELSE k
  IN /\ credit' = credit - (k-m)
     /\ pending' = left \cup {waiting[i] : i \in 1..m}
     /\ waiting' = SubSeq(waiting,m+1,Len(waiting))
     /\ port' = port \o SubSeq(waiting,1,m) \o out
     /\ UNCHANGED <<next,closed>>
giveUp ==
  /\ \E i \in pending :
      IF TRUE \* credit fence
      THEN /\ pending' = pending \ {i} /\ timedOut' = timedOut+1
           /\ asked' = IF asked = 0 THEN timedOut' ELSE asked
           /\ port' = IF asked = 0 THEN Append(port,0) ELSE port
           /\ UNCHANGED <<next,waiting,credit,closed>>
      ELSE Free(1, pending \ {i}, <<>>) /\ UNCHANGED <<timedOut,asked>>
  /\ UNCHANGED replies
answer ==
  /\ ~closed /\ replies # <<>> /\ replies' = Tail(replies)
  /\ LET i == Head(replies) IN
     IF i = 0 THEN \* _onTaken
       /\ timedOut' = timedOut - asked /\ asked' = timedOut'
       /\ Free(asked, pending, IF timedOut' > 0 THEN <<0>> ELSE <<>>)
     ELSE IF i \in pending \* pending fence
       THEN Free(1, pending \ {i}, <<>>) /\ UNCHANGED <<timedOut,asked>>
     ELSE UNCHANGED <<next,waiting,pending,credit,timedOut,asked,port,closed>>
close ==
  /\ ~closed /\ closed' = TRUE /\ credit' = 0 /\ pending' = {}
  /\ timedOut' = 0 /\ asked' = 0
  /\ waiting' = <<>> /\ UNCHANGED <<port,replies,next>>
Next == sendBulk \/ giveUpBuffered \/ serve \/ giveUp \/ answer \/ close
Spec == Init /\ [][Next]_vars /\ WF_vars(serve) /\ WF_vars(answer) /\ WF_vars(giveUp)
Credits == credit = Cardinality(pending) + timedOut /\ credit <= 2
           /\ asked <= timedOut /\ (closed => credit = 0)
Calls == {i \in 1..Len(port) : port[i] # 0}
\* However often they time out, no more calls than the window on the port.
PortBound == Cardinality(Calls) <= 2
\* A coordinator that comes to them again gives every credit back.
Returned == <>[](credit = 0 /\ waiting = <<>>)
=============================================================================
