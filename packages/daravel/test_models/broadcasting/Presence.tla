----------------------------- MODULE Presence -----------------------------
\* Two connections of one user, on two servers that live, and somebody who is
\* on the channel already and watches. A step is one statement of _join, _write
\* and _leave (DatabaseChannelState, without a limit of members), or a frame
\* sent by _sendJoined and _leave of the Pusher server's _Connection. In Redis a
\* join under a limit goes this way too (_writeCapped); any other, and a leave,
\* is one script that tells of it (Reconcile, with Together).
EXTENDS Naturals, FiniteSets
VARIABLE x
vars == x
Tabs == {1,2}
\* pc     where each connection is; seq its order (id, INCR), rows those
\*        written, gone those whose client went away
\* view   the watcher shows the user; raw frames sent, heard those passed on
Init ==
  x = [pc |-> [i \in Tabs |-> "new"], seq |-> [i \in Tabs |-> 0],
       gone |-> {}, rows |-> {}, view |-> FALSE, raw |-> 0, heard |-> 0,
       lost |-> FALSE, duplicate |-> FALSE, wrongLast |-> FALSE]
Go(y) == x' = y

\* The order is given before the row can be seen.
Allocate(i) ==
  /\ x.pc[i] = "new"
  /\ Go([x EXCEPT !.seq[i] = 1+Cardinality({j \in Tabs : x.seq[j] > 0}),
                  !.pc[i] = "write"])
Write(i) ==
  /\ x.pc[i] = "write"
  /\ Go([x EXCEPT !.rows = @ \cup {i}, !.pc[i] = "read"])
Members(i) ==
  /\ x.pc[i] = "read"
  /\ LET first == \A j \in x.rows : x.seq[i] <= x.seq[j]
     IN Go([x EXCEPT !.pc[i] = IF first THEN "add" ELSE "joined"])
\* The client goes away, also during the join, which is told all the same.
PeerLeft(i) ==
  /\ i \notin x.gone /\ x.pc[i] \in {"write","read","add","joined"}
  /\ Go([x EXCEPT !.gone = @ \cup {i}])
\* A frame reaches the watcher at once; _deliver drops what it knows.
SendJoined(i) ==
  /\ x.pc[i] = "add"
  /\ LET send == ~x.view \* fresh guard
     IN Go([x EXCEPT !.raw = @+1, !.view = TRUE, !.pc[i] = "joined",
                     !.heard = IF send THEN @+1 ELSE @,
                     !.duplicate = @ \/ (send /\ x.view)])
\* The server dies before it tells.
DieJoining(i) ==
  /\ x.pc[i] \in {"read","add"} /\ x.pc[3-i] # "dead"
  /\ Go([x EXCEPT !.pc[i] = "dead"])
LeaveRead(i) ==
  /\ i \in x.gone /\ x.pc[i] \in {"joined","retry"}
  \* It remembers the connection, so one that is not there was deleted by
  \* the try before.
  /\ LET none == i \notin x.rows /\ FALSE \* retry guard
     IN Go([x EXCEPT !.pc[i] = IF none THEN "done" ELSE "delete"])
Delete(i) ==
  /\ x.pc[i] = "delete"
  /\ Go([x EXCEPT !.rows = @ \ {i}, !.pc[i] = "left"])
\* _leave fails after the deletion, and is tried once more (_leaveAgain).
LostReply(i) ==
  /\ x.pc[i] = "left" /\ ~x.lost
  /\ Go([x EXCEPT !.pc[i] = "retry", !.lost = TRUE])
Others(i) ==
  /\ x.pc[i] = "left"
  /\ LET last == x.rows = {} \* last guard
     IN Go([x EXCEPT !.wrongLast = @ \/ (last /\ x.rows # {}),
                     !.pc[i] = IF last THEN "remove" ELSE "done"])
SendRemoved(i) ==
  /\ x.pc[i] = "remove"
  /\ Go([x EXCEPT !.view = FALSE, !.pc[i] = "done"])
Next == \E i \in Tabs :
  Allocate(i) \/ Write(i) \/ Members(i) \/ PeerLeft(i) \/ SendJoined(i)
  \/ DieJoining(i) \/ LeaveRead(i) \/ Delete(i) \/ LostReply(i)
  \/ Others(i) \/ SendRemoved(i)
Spec == Init /\ [][Next]_vars

Dead == \E i \in Tabs : x.pc[i] = "dead"
Active == {i \in Tabs : x.pc[i] = "joined" /\ i \notin x.gone}
Settled == \A i \in Tabs : x.pc[i] \in {"new","done","dead"} \/ i \in Active
Shape == x.heard <= x.raw /\ x.rows \subseteq Tabs
\* What holds.
Fresh == ~x.duplicate
LastOnly == ~x.wrongLast
OnceHeard == x.rows = Tabs => x.heard <= 1
CleanClose == Settled /\ ~Dead => x.rows = Active
Removed == Settled /\ x.rows = {} => ~x.view
\* What does not: the server dies between the write and the frame (Added), a
\* leave on one server and a join on the other at once (Accurate), and two
\* frames for one user, of which clients hear one (OnceRaw).
Added == Settled /\ Active # {} => x.heard > 0
Accurate == Settled /\ Active # {} /\ x.heard > 0 => x.view
OnceRaw == x.rows = Tabs => x.raw <= 1
=============================================================================
