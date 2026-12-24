--------------------------- MODULE QueueTrace ---------------------------
EXTENDS Queue, TraceData, Sequences, TLC

VARIABLE pos
TraceInit ==
    /\ Init /\ tries = Limits /\ pos = 0

Bit(b) == IF b THEN 1 ELSE 0
StateOf(i) ==
    IF attempts < worker[i].a THEN "gone"
    ELSE IF ~Same(i) THEN "lost"
    ELSE IF held THEN "held" ELSE "ended"

\* Match the caller's arguments even on refusal. A returned zero is an
\* observation too. Read effects from the corresponding Queue transition.
ByWorker(i,e) ==
    LET args == <<i, worker[i].a, worker[i].r>>
        call(op) == <<op>> \o args
        owned == held /\ Same(i)
    IN
    \/ /\ PopReply(i) /\ e = <<"pop", i, attempts', res', "ok">>
    \/ /\ LostPopReply(i) /\ e = <<"pop", i, attempts', res', "lost">>
    \/ /\ e = Append(call("touch"), Bit(owned))
       /\ IF owned THEN Extend(i) ELSE At(i,"run") /\ Ran(i) /\ UNCHANGED vars
    \/ /\ Release(i)
       /\ \E dest \in {"ready","delayed"} :
             /\ e = call("release") \o <<dest, Bit(q' # q)>>
             /\ (q' = q \/ q' = dest)
    \/ /\ DeleteOwned(i)
       /\ e = Append(call("delete"), Bit(worker'[i].pc \in {"ok","failed"}))
    \* No reply: 1 it removed the job, 0 it was refused, -1 it never ran.
    \/ /\ LostDelete(i)
       /\ \/ q' # q /\ e = Append(call("lostDelete"),1)
          \/ q' = q /\ ~Same(i) /\ e = Append(call("lostDelete"),0)
          \/ q' = q /\ e = Append(call("lostDelete"),-1)
    \/ /\ ReservationOf(i) /\ e = Append(call("state"), StateOf(i))
    \/ /\ Owns(i) /\ e = Append(call("owns"), Bit(~At(i,"idle")'))
    \/ /\ Log(i) /\ e = Append(call("log"), IF At(i,"remove")' THEN row' ELSE 0)
    \/ /\ FindEarlier(i) /\ e = Append(call("earlier"), worker'[i].old)
    \/ /\ Replace(i)
       /\ e = call("replace") \o <<worker[i].old, IF At(i,"remove")' THEN row' ELSE 0>>
    \/ /\ TakeBack(i) /\ e = call("takeBack") \o <<worker[i].n, Bit(row' # row)>>
    \/ /\ Announce(i) /\ e = Append(call("announce"), worker[i].pc)
    \/ /\ i \notin Blind /\ e = call("crash") /\ Crash(i)

Observe(e) ==
    \/ \E i \in Workers : ByWorker(i,e)
    \/ /\ Reclaim /\ e = <<"reclaim", report.a, report.r, Bit(q' # q)>>
    \/ /\ e = <<"find", row>>
       /\ IF row = 0 THEN tx = "idle" /\ UNCHANGED vars ELSE RetryFind
    \/ /\ RetryForget /\ e = <<"forget", cmd, Bit(tx' = "lock")>>
    \/ /\ RetryPush
       /\ e = <<"push", cmd, IF tx' = "idle" THEN -1 ELSE Bit(q' # q)>>
    \/ /\ e = <<"commit", cmd>> /\ Commit
    \/ /\ e = <<"abort", cmd>> /\ (EarlyAbort \/ LostPushReplyOrCrash)

\* All other effects are observed. Pure invisible stutters can be erased.
TraceNext ==
    /\ pos < Len(Trace)
    /\ \/ /\ UNCHANGED pos /\ (Deadline \/ \E i \in Blind : Crash(i))
       \/ /\ pos' = pos+1 /\ Observe(Trace[pos+1])
    \* Check the complete step against the imported relation as well.
    /\ [Next]_vars

\* TLC visits every reachable prefix. A stuck branch is not a verdict.
Progress == PrintT(<<"prefix", pos>>)
=========================================================================
