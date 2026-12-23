------------------------------ MODULE Queue ------------------------------
EXTENDS Integers

CONSTANTS Workers, MaxPops, MaxRetries, Tries
VARIABLES q, pops, base, worker, report, row, tx, cmd, calls, pushed,
          success, events, alarm

vars == <<q, pops, base, worker, report, row, tx, cmd, calls, pushed,
          success, events, alarm>>
redis == <<q, pops, base>>
retry == <<tx, cmd, calls>>
history == <<success, events>>
held == q \in {"held", "expired"}
attempts == IF q = "gone" THEN -1 ELSE pops - base
\* pops is a ghost delivery serial. base is its value at the last real push.
\* No implementation guard compares delivery serials. Each delivery inserts
\* at most once, so its serial also supplies a fresh SQL row id (0 = absent).
Idle == [pc |-> "idle", n |-> 0, a |-> 0, old |-> 0]
Empty == [n |-> 0, a |-> 0]
Init ==
    /\ q = "ready" /\ pops = 0 /\ base = 0
    /\ worker = [i \in Workers |-> Idle] /\ report = Empty
    /\ row = 0 /\ tx = "idle" /\ cmd = 0 /\ calls = 0 /\ pushed = FALSE
    /\ success = FALSE /\ events = {} /\ alarm = ""

At(i,p) == worker[i].pc = p
Go(i,p) == worker' = [worker EXCEPT ![i] = IF p = "idle" THEN Idle
                                           ELSE [@ EXCEPT !.pc = p]]
Same(i) == attempts = worker[i].a
Current(t) == pops = t.n
Enqueue(i) == worker[i].n - worker[i].a
Ran(i) == worker[i].a <= Tries
Quiet == alarm' = ""
\* A mismatch is a script-level violation even if an earlier defect also
\* occurred. Equal attempts need not imply the same delivery across retries.
Check(t,op) ==
    alarm' = CASE attempts # t.a -> "mismatch"
               [] ~Current(t) -> op
               [] OTHER -> ""

\* RedisQueue.pop (script _pop), with the migration of what is due. One UUID.
\* JobProcessor._processHeld begins at once, or fails it before it runs.
Pop(i,lost) ==
    /\ At(i,"idle") /\ pops < MaxPops
    /\ q \in {"ready", "due", "expired"}
    /\ q' = "held" /\ pops' = pops + 1 /\ UNCHANGED base
    /\ worker' = [worker EXCEPT ![i] = IF lost THEN Idle ELSE
          [pc |-> "run", n |-> pops+1, a |-> attempts+1, old |-> 0]]
    /\ Quiet /\ UNCHANGED <<report, row, retry, pushed, history>>
PopReply(i) == Pop(i,FALSE)
LostPopReply(i) == Pop(i,TRUE)

Deadline ==
    /\ q \in {"held","delayed"}
    /\ q' = IF held THEN "expired" ELSE "due"
    /\ Quiet /\ UNCHANGED <<pops, base, worker, report, row, retry, pushed, history>>

\* A replacement process can use the same worker slot. A supervisor may
\* have one outstanding attempt report (HorizonMaster._reclaim).
Crash(i) ==
    /\ ~At(i,"idle") /\ Go(i,"idle")
    /\ report' \in {report, [n |-> worker[i].n, a |-> worker[i].a]}
    /\ Quiet /\ UNCHANGED <<redis, row, retry, pushed, history>>

\* RedisQueue.reclaimReservation (script _reclaim), for a reported death.
Reclaim ==
    /\ report # Empty /\ report' = Empty
    /\ IF held /\ attempts = report.a \* reclaim fence
       THEN /\ q' = "ready" /\ Check(report,"reclaim")
       ELSE /\ UNCHANGED q /\ Quiet
    /\ UNCHANGED <<pops, base, worker, row, retry, pushed, history>>

\* RedisQueue.extend (script _touch). Failed calls and fresh-to-fresh are
\* stutters.
Extend(i) ==
    /\ At(i,"run") /\ Ran(i)
    /\ held /\ Same(i) \* touch fence
    /\ q' = "held" /\ Check(worker[i],"extend")
    /\ UNCHANGED <<pops, base, worker, report, row, retry, pushed, history>>

\* RedisQueue.release (script _release) from JobProcessor._release.
Release(i) ==
    /\ At(i,"run") /\ Ran(i) /\ Go(i,"idle")
    /\ IF held /\ Same(i) \* release fence
       THEN /\ q' \in {"ready","delayed"} /\ Check(worker[i],"release")
       ELSE /\ UNCHANGED q /\ Quiet
    /\ UNCHANGED <<pops, base, report, row, retry, pushed, history>>

\* JobProcessor._recordThenFinish asks RedisQueue.owns, before the record and
\* after one that was refused.
Owns(i) ==
    /\ At(i,"run") \/ At(i,"recheck")
    /\ Go(i, IF ~Same(i) THEN "idle" ELSE IF At(i,"run") THEN "log" ELSE "find")
    /\ Quiet /\ UNCHANGED <<redis, report, row, retry, pushed, history>>

Locked == tx \in {"lock","sent"}
\* DatabaseFailedJobProvider.log. The unique uuid waits for retry's DELETE.
Log(i) ==
    /\ At(i,"log") \/ At(i,"replace")
    /\ ~Locked
    /\ IF row = 0
       THEN /\ row' = worker[i].n /\ pushed' = FALSE /\ Go(i,"remove")
            /\ alarm' = IF held /\ worker[i].n # pops THEN "staleLog" ELSE ""
       ELSE /\ UNCHANGED <<row,pushed>> /\ Quiet
            /\ Go(i, IF At(i,"log") THEN "recheck" ELSE "idle")
    /\ UNCHANGED <<redis, report, retry, history>>

\* JobProcessor._recordAgain. A plain SELECT sees committed data.
FindEarlier(i) ==
    /\ At(i,"find")
    /\ IF row = 0 THEN Go(i,"idle")
       ELSE IF ~Ran(i) THEN Go(i,"remove")
       ELSE worker' = [worker EXCEPT ![i].pc = "forget", ![i].old = row]
    /\ Quiet /\ UNCHANGED <<redis, report, row, retry, pushed, history>>
ForgetEarlier(i) ==
    /\ At(i,"forget") /\ ~Locked
    /\ IF row = worker[i].old THEN /\ row' = 0 /\ pushed' = FALSE
       ELSE UNCHANGED <<row,pushed>>
    /\ Go(i,"replace") /\ Quiet
    /\ UNCHANGED <<redis, report, retry, history>>

\* JobProcessor._finish -> RedisQueue.deleteOwned (script _delete).
\* Only attempts checked, including for waiting jobs. Success is durable
\* completion here, independent of later Dart events or a lost delete reply.
DeleteOwned(i) ==
    /\ (At(i,"run") /\ Ran(i)) \/ At(i,"remove")
    /\ IF Same(i) \* delete fence
       THEN /\ q' = "gone" /\ success' = (At(i,"run") /\ Enqueue(i) = base)
            /\ events' = events \cup {<<Enqueue(i),"won">>}
            /\ IF <<Enqueue(i),"won">> \in events
               THEN alarm' = "wonTwice"
               ELSE Check(worker[i],"delete")
            /\ Go(i,IF At(i,"run") THEN "ok" ELSE "failed")
       ELSE /\ UNCHANGED <<q,success,events>> /\ Quiet
            /\ Go(i,IF At(i,"run") THEN "state" ELSE "failState")
    /\ UNCHANGED <<pops, base, report, row, retry, pushed>>

\* RedisQueue.reservationOf (script _state) from JobProcessor._isLost.
\* Only a higher attempt is .lost. The failure path ignores the boolean.
ReservationOf(i) ==
    /\ At(i,"state") \/ At(i,"failState")
    /\ Go(i, IF At(i,"failState") THEN "failed"
             ELSE IF attempts > worker[i].a THEN "idle" ELSE "ok")
    /\ Quiet /\ UNCHANGED <<redis, report, row, retry, pushed, history>>

\* JobProcessed of _processHeld, the hook and JobFailed of _fail. Compare
\* within the original enqueue, even if the notification occurs after a retry.
Announce(i) ==
    LET e == Enqueue(i)
        pair == <<e,worker[i].pc>>
    IN /\ At(i,"ok") \/ At(i,"failed")
       /\ events' = events \cup {pair}
       /\ alarm' = CASE pair \in events -> IF At(i,"ok") THEN "twoOK" ELSE "twoFailures"
                      [] <<e,"ok">> \in events \/ <<e,"failed">> \in events -> "mixed"
                      [] OTHER -> ""
       /\ Go(i,"idle")
       /\ UNCHANGED <<redis, report, row, retry, pushed, success>>

\* QueueManager.retryFailed and _push. Redis takes the branch with the record
\* in a transaction (_canPushWithin). Empty finds and commands with no effects stutter.
RetryFind ==
    /\ tx = "idle" /\ calls < MaxRetries /\ row # 0
    /\ cmd' = row /\ calls' = calls+1 /\ tx' = "read"
    /\ Quiet /\ UNCHANGED <<redis, worker, report, row, pushed, history>>
RetryForget ==
    /\ tx = "read"
    /\ IF row = cmd THEN /\ tx' = "lock" /\ UNCHANGED cmd
       ELSE /\ tx' = "idle" /\ cmd' = 0
    /\ Quiet /\ UNCHANGED <<redis, worker, report, row, calls, pushed, history>>

\* RedisQueue.push (script _push): 1 when it was pushed, 0 when it waits for
\* its first attempt, -1 (JobStillQueuedException, which rolls back) when it
\* was attempted.
RetryPush ==
    /\ tx = "lock"
    /\ IF q = "gone" \* push fence
       THEN /\ tx' = "sent" /\ UNCHANGED cmd
            /\ q' = "ready" /\ base' = pops /\ success' = FALSE /\ pushed' = TRUE
            /\ alarm' = IF q # "gone" THEN "overwrite"
                        ELSE IF pushed THEN "twice" ELSE ""
       ELSE /\ IF attempts = 0 \* queued fence
               THEN tx' = "sent" /\ UNCHANGED cmd
               ELSE tx' = "idle" /\ cmd' = 0
            /\ UNCHANGED <<q,base,success,pushed>> /\ Quiet
    /\ UNCHANGED <<worker, report, pops, row, calls, events>>
Commit ==
    /\ tx = "sent" /\ tx' = "idle" /\ cmd' = 0
    /\ row' = 0 /\ pushed' = FALSE
    /\ alarm' = IF pushed THEN "" ELSE "noPush"
    /\ UNCHANGED <<redis, worker, report, calls, history>>
Abort ==
    /\ tx # "idle" /\ tx' = "idle" /\ cmd' = 0
    /\ Quiet /\ UNCHANGED <<redis, worker, report, row, calls, pushed, history>>
LostPushReplyOrCrash == tx = "sent" /\ Abort
EarlyAbort == tx # "sent" /\ Abort

Work(i) == Release(i) \/ Owns(i) \/ Log(i) \/ FindEarlier(i) \/ ForgetEarlier(i)
           \/ DeleteOwned(i) \/ ReservationOf(i) \/ Announce(i)
Poll == \E i \in Workers : PopReply(i)
Command == RetryForget \/ RetryPush \/ Commit
Next ==
    \/ Deadline \/ Reclaim \/ RetryFind \/ Command \/ EarlyAbort \/ LostPushReplyOrCrash
    \/ \E i \in Workers : PopReply(i) \/ LostPopReply(i) \/ Work(i) \/ Extend(i) \/ Crash(i)
Spec == Init /\ [][Next]_vars

NoLoss == q # "gone" \/ row # 0 \/ success
\* BFS witness for a fair stuttering tail, independent of TLC's SCC order.
NoStranding == NoLoss \/ tx # "idle" \/ (\E i \in Workers : ~At(i,"idle"))
SingleSuccess == alarm # "twoOK"
SingleFinish == alarm \notin {"twoOK","twoFailures","mixed"}
SingleFailure == alarm # "twoFailures"
ConsistentOutcome == alarm # "mixed"
OwnerRecords == alarm # "staleLog"
SingleWinner == alarm # "wonTwice"
OwnerDeletes == alarm \notin {"delete","wonTwice"}
OwnerReleases == alarm # "release"
OwnerExtends == alarm # "extend"
OwnReport == alarm # "reclaim"
RetryAtMostOnce == alarm # "twice"
RetryAtLeastOnce == alarm # "noPush"
Guarded == alarm \notin {"mismatch","overwrite"}
Shape ==
    /\ q \in {"ready","delayed","due","held","expired","gone"}
    /\ base <= pops /\ pops <= MaxPops /\ calls <= MaxRetries
    /\ row \in 0..pops /\ (pushed => row # 0)
    /\ (Locked => row = cmd /\ row # 0)
    /\ \A i \in Workers : worker[i].n <= pops /\ worker[i].a <= worker[i].n

\* Exclude only infinite tails that need another pop beyond the search
\* budget. Lost jobs (gone) remain eligible, including pure stuttering.
WouldPop == q \in {"ready","due","expired"} /\ (\E i \in Workers : At(i,"idle"))
WithinBound == []<>(pops < MaxPops \/ ~WouldPop)
Fair == WF_vars(Deadline) /\ WF_vars(Poll) /\ WF_vars(Command)
        /\ (\A i \in Workers : WF_vars(Work(i)))
LiveSpec == Spec /\ Fair /\ WithinBound
Ends == <>[](q = "gone" /\ (success \/ row # 0))
=============================================================================
