---------------------------- MODULE SqlQueue ----------------------------
EXTENDS Integers
CONSTANTS Workers, Limit
VARIABLES q, n, worker, result, lock, gave, alarm
vars == <<q,n,worker,result,lock,gave,alarm>>
Idle == [pc |-> "idle", a |-> 0]
Init ==
    /\ q = "ready" /\ n = 0 /\ result = "none"
    /\ worker = [i \in Workers |-> Idle]
    /\ lock \in {"mine","none"} /\ gave = 0 /\ alarm = ""

At(i,p) == worker[i].pc = p
Go(i,p) == worker' = [worker EXCEPT ![i] = IF p = "idle" THEN Idle
                                            ELSE [@ EXCEPT !.pc = p]]
Held == q \in {"held","expired"}
Eligible == q \in {"ready","expired"}
Same(i) == worker[i].a = n
Rest == <<result,lock,gave,alarm>>

\* DatabaseQueue.pop, _available. Save the attempts and whether reserved.
Read(i) ==
    /\ At(i,"idle") /\ Eligible /\ n < Limit
    /\ worker' = [worker EXCEPT ![i] = [pc |-> q, a |-> n]]
    /\ UNCHANGED <<q,n,Rest>>

\* DatabaseQueue._claimFirst. An extension after a stale read changes
\* reserved_at. Invalidate that snapshot even if the new lease expires too.
Claim(i) ==
    /\ worker[i].pc \in {"ready","expired","obsolete"}
    /\ IF Same(i) /\ worker[i].pc = q
       THEN /\ q' = "held" /\ n' = n+1
            /\ worker' = [worker EXCEPT ![i] = [pc |-> "begin", a |-> n+1]]
            /\ alarm' = IF ~Eligible THEN "double" ELSE ""
       ELSE /\ Go(i,"idle") /\ UNCHANGED <<q,n,alarm>>
    /\ UNCHANGED <<result,lock,gave>>

\* Passage of retry_after or available_at as observed by DatabaseQueue.pop.
Deadline ==
    /\ q \in {"held","delayed"} /\ q' = IF Held THEN "expired" ELSE "ready"
    /\ UNCHANGED <<n,worker,Rest>>

\* _Reservation._tick -> DatabaseQueue.extend. Only a change matters here.
Extend(i) ==
    /\ worker[i].pc \in {"begin","run"} /\ Same(i) /\ q = "expired"
    /\ q' = "held"
    /\ worker' = [j \in Workers |-> IF At(j,"expired")
          THEN [worker[j] EXCEPT !.pc = "obsolete"] ELSE worker[j]]
    /\ UNCHANGED <<n,Rest>>

\* JobProcessor._process, _Reservation.begin. Two tries. A due check may
\* renew a lease (Extend); after losing the row the handler does not begin.
Begin(i) ==
    /\ At(i,"begin")
    /\ Go(i, IF worker[i].a > 2 THEN "fail"
             ELSE IF Held /\ Same(i) THEN "run" ELSE "idle")
    /\ UNCHANGED <<q,n,Rest>>

\* JobProcessor._process, including explicit release and permanent failure.
Return(i) ==
    /\ At(i,"run") /\ \E p \in {"delete","release","fail"} : Go(i,p)
    /\ UNCHANGED <<q,n,Rest>>
\* JobProcessor.failsAfterTimeout, no maxExceptions or retryUntil.
Timeout(i) ==
    /\ At(i,"run") /\ Go(i,IF worker[i].a >= 2 THEN "fail" ELSE "release")
    /\ UNCHANGED <<q,n,Rest>>

\* JobProcessor._release -> DatabaseQueue.release, _owned.
Release(i) ==
    /\ At(i,"release") /\ Go(i,"idle")
    /\ IF Held /\ Same(i) THEN q' \in {"ready","delayed"} ELSE UNCHANGED q
    /\ alarm' = IF ~Same(i) /\ q' # q THEN "stale" ELSE ""
    /\ UNCHANGED <<n,result,lock,gave>>

\* JobProcessor._recordThenFinish with the queue connection named explicitly
\* and failed.connection omitted. Both resolve to the default.
Resolved(name) == IF name = "omitted" THEN "default" ELSE name
Together == Resolved("default") = Resolved("omitted")
\* First visible write when the two tables are treated as separate.
Record(i) ==
    /\ ~Together /\ At(i,"fail") /\ Same(i) /\ Held
    /\ Go(i,"logged") /\ result' = "failed"
    /\ UNCHANGED <<q,n,lock,gave,alarm>>

\* DatabaseQueue.deleteOwned and, for a unique job, DatabaseStore.releaseLock.
\* _finish gives back first and _recordThenFinish logs first. In the same
\* transaction a refused DELETE rolls those writes back.
Finish(i) ==
    /\ At(i,"delete") \/ At(i,"logged")
       \/ (At(i,"fail") /\ (Together \/ ~Same(i) \/ ~Held))
    /\ Go(i,"idle") /\ UNCHANGED n
    /\ IF Held /\ Same(i)
       THEN /\ q' = "gone"
            /\ result' = IF At(i,"delete") THEN "done" ELSE "failed"
            /\ IF lock = "mine"
               THEN /\ lock' = "none" /\ gave' = gave+1
                    /\ alarm' = IF lock = "later" THEN "unlock"
                                ELSE IF ~Same(i) THEN "stale" ELSE ""
               ELSE /\ UNCHANGED <<lock,gave>>
                    /\ alarm' = IF ~Same(i) THEN "stale" ELSE ""
       ELSE UNCHANGED <<q,Rest>>

\* DatabaseStore.acquireLock by a second dispatch after uniqueFor.
TakeOver ==
    /\ lock = "mine" /\ lock' = "later"
    /\ UNCHANGED <<q,n,worker,result,gave,alarm>>

\* Worker death (also rollback of in-flight SQL), or a failed transaction
\* that leaves the reservation. A replacement can use the same slot.
Crash(i) ==
    /\ ~At(i,"idle") /\ Go(i,"idle")
    /\ UNCHANGED <<q,n,Rest>>

Work(i) == Claim(i) \/ Begin(i) \/ Return(i) \/ Timeout(i)
           \/ Release(i) \/ Record(i) \/ Finish(i)
Poll == \E i \in Workers : Read(i)
Next == Deadline \/ TakeOver \/ Poll
        \/ \E i \in Workers : Work(i) \/ Extend(i) \/ Crash(i)
Spec == Init /\ [][Next]_vars

NoLoss == q # "gone" \/ result \in {"done","failed"}
FailureAtomic == result # "failed" \/ q = "gone"
OneLease == alarm \notin {"double","stale"} /\ n <= Limit
OwnerOnly == alarm # "unlock" /\ gave <= 1 /\ (q = "gone" => lock # "mine")
\* Progress excludes perpetual crashes and tails needing a further pop.
LiveSpec == Spec /\ WF_vars(Poll) /\ WF_vars(Deadline)
            /\ (\A i \in Workers : WF_vars(Work(i)))
            /\ <>[][(~\E i \in Workers : Crash(i))]_vars
            /\ []<>(n < Limit \/ ~Eligible)
Ends == <>(q = "gone")
=============================================================================
