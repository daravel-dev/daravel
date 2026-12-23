------------------------------- MODULE Locks -------------------------------
(* One lock of the process cache. A's call is on the port; B is on another
   channel. The letter in owner is which of the two has it; "same" means that
   both give the same owner string. A's timeout is 2. *)
EXTENDS Naturals
VARIABLES op, same, ttl, t, owner, until, pc, client, undo, crossed, after, stale, revived
params == <<op,same,ttl>>
Init ==
  /\ op \in {"acquire","refresh","release"} /\ same \in BOOLEAN /\ ttl \in {1,3}
  /\ t = 0 /\ owner = IF op = "acquire" THEN "-" ELSE "A"
  /\ until \in (IF op = "acquire" THEN {0} ELSE {1,3})
  /\ pc = "port" /\ client = "wait" /\ undo = FALSE
  /\ crossed = FALSE /\ after = FALSE /\ stale = FALSE /\ revived = FALSE

Live == owner # "-" /\ t < until
Mine == Live /\ (owner = "A" \/ same)
Tick ==
  /\ t < 4 /\ t' = t+1
  /\ UNCHANGED <<params,owner,until,pc,client,undo,crossed,after,stale,revived>>
acquireB ==
  /\ ~Live /\ owner # "B"
  /\ owner' = "B" /\ until' = t+3
  /\ UNCHANGED <<params,t,pc,client,undo,crossed,after,stale,revived>>

\* Coordinator._expiredNow and the store's lock call are one run of the
\* coordinator's isolate. A release has no deadline.
drop ==
  /\ pc = "port" /\ op # "release" /\ t >= 2 /\ pc' = "dropped"
  /\ UNCHANGED <<params,t,owner,until,client,undo,crossed,after,stale,revived>>
serve ==
  LET ok == IF op = "acquire" THEN ~Live ELSE Mine
  IN /\ pc = "port"
     /\ (op = "release" \/ t < 2) \* deadline fence
     /\ pc' = IF ok THEN "yes" ELSE "no"
     /\ after' = (ok /\ client = "timeout" /\ op # "release")
     /\ crossed' = (op # "acquire" /\ ok /\ owner = "B")
     /\ owner' = IF ~ok THEN owner ELSE IF op = "release" THEN "-"
                  ELSE IF op = "refresh" THEN owner ELSE "A"
     /\ until' = IF ok /\ op # "release" THEN t+ttl ELSE until
     /\ revived' = (op = "refresh" /\ ok /\ ~Live)
     /\ UNCHANGED <<params,t,client,undo,stale>>

giveUp ==
  /\ client = "wait" /\ t >= 2 /\ client' = "timeout"
  /\ undo' = (op = "acquire") \* undo fence
  /\ UNCHANGED <<params,t,owner,until,pc,crossed,after,stale,revived>>
\* ProcessStore.acquireLock, refreshLock: a yes that took as long as the lock
\* lasts is a no (_ranOut), and an acquisition is taken back.
answer ==
  LET inTime == t < ttl \* answer fence
      yes == pc = "yes" /\ (op = "release" \/ inTime)
  IN /\ client = "wait" /\ pc \in {"yes","no"}
     /\ client' = IF yes THEN "yes" ELSE "no"
     /\ undo' = (op = "acquire" /\ pc = "yes" /\ ~yes)
     /\ stale' = (op # "release" /\ yes /\ (~Live \/ owner # "A"))
     /\ UNCHANGED <<params,t,owner,until,pc,crossed,after,revived>>
\* Behind the acquisition on the same port, both critical.
undoAcquire ==
  /\ undo /\ pc # "port"
  /\ undo' = FALSE /\ owner' = IF Mine THEN "-" ELSE owner
  /\ crossed' = (Mine /\ owner = "B")
  /\ UNCHANGED <<params,t,until,pc,client,after,stale,revived>>
Next == Tick \/ acquireB \/ drop \/ serve \/ giveUp \/ answer \/ undoAcquire

Distinct == ~same => ~crossed
Compensated == op = "acquire" /\ client \in {"timeout","no"} /\ ~undo
               /\ pc # "port" => ~(Live /\ owner = "A")
ExpiredRefresh == ~revived
NothingLate == ~after
AcquireStale == op = "acquire" /\ ~same => ~stale
RefreshStale == op = "refresh" /\ ~same => ~stale
\* The same owner string given twice: see the README.
ReuseRelease == op = "release" => ~crossed
ReuseRefresh == op = "refresh" => ~crossed
ReuseUndo == op = "acquire" => ~crossed
=============================================================================
