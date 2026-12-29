------------------------------ MODULE Queue ------------------------------
EXTENDS Integers

CONSTANTS Workers, Old, LostReplies, MaxPops, MaxRetries, MaxTries
\* Which replies about a removal can be lost: that of the first one, and with
\* "again" what the worker asks after that as well (Redis is gone for longer).
ASSUME Old \subseteq Workers /\ LostReplies \subseteq {"removal","again"}
VARIABLES q, pops, base, res, worker, tries, report, row, mark, tx, cmd, calls,
          success, events, alarm

vars == <<q, pops, base, res, worker, tries, report, row, mark, tx, cmd, calls,
          success, events, alarm>>
redis == <<q, pops, base, res>>
table == <<row, mark>>
retry == <<tx, cmd, calls>>
history == <<success, events>>
held == q \in {"held", "expired"}
attempts == IF q = "gone" THEN -1 ELSE pops - base

\* pops is a ghost delivery serial, base its value at the last real push, so
\* that the attempts are the difference. res is the field `reservation` of the
\* job: the serial stands for the identity that no other reservation has (0 is
\* none). Workers in Old are of 1.32: they do not write the field, and compare
\* attempts only. row is the id of the record in failed_jobs, 0 without one:
\* the serial of the delivery that wrote it, which writes one at most.
\*
\* mark is a ghost of that record: "pushed", a retry has pushed its job but is
\* not committed; "kept", its writer lost the job on the last try;
\* "orphan", its writer died before it removed the job; "doubt", its writer
\* never learned what became of the job.
Idle == [pc |-> "idle", n |-> 0, a |-> 0, r |-> 0, old |-> 0]
Empty == [n |-> 0, a |-> 0, r |-> 0, h |-> FALSE]
Init ==
    /\ q = "ready" /\ pops = 0 /\ base = 0 /\ res = 0
    /\ worker = [i \in Workers |-> Idle] /\ report = Empty
    /\ tries \in [Workers -> 1..MaxTries]
    /\ row = 0 /\ mark = "" /\ tx = "idle" /\ cmd = 0 /\ calls = 0
    /\ success = FALSE /\ events = {} /\ alarm = ""

At(i,p) == worker[i].pc = p
Go(i,p) == worker' = [worker EXCEPT ![i] = IF p = "idle" THEN Idle
                                           ELSE [@ EXCEPT !.pc = p]]
\* RedisQueue._mine
Mine(t) == t.r = 0 \/ res = t.r
Same(i) == attempts = worker[i].a /\ Mine(worker[i]) \* attempts fence
Current(t) == pops = t.n
Enqueue(i) == worker[i].n - worker[i].a
Ran(i) == worker[i].a <= tries[i]
\* FailureRecord.exceedsTries of the next reservation
Last(i) == worker[i].a + 1 > tries[i]
Quiet == alarm' = ""
\* What a worker of 1.32 does wrong is its own, and told apart.
Blame(i,op) == IF i \in Old THEN "old" ELSE op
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
    /\ res' = IF i \in Old THEN res ELSE pops + 1
    /\ worker' = [worker EXCEPT ![i] = IF lost THEN Idle ELSE
          [pc |-> "run", n |-> pops+1, a |-> attempts+1,
           r |-> IF i \in Old THEN 0 ELSE pops+1, old |-> 0]]
    /\ Quiet /\ UNCHANGED <<tries, report, table, retry, history>>
PopReply(i) == Pop(i,FALSE)
LostPopReply(i) == Pop(i,TRUE)

Deadline ==
    /\ q \in {"held","delayed"}
    /\ q' = IF held THEN "expired" ELSE "due"
    /\ Quiet /\ UNCHANGED <<pops, base, res, worker, tries, report, table, retry, history>>

\* A replacement process can use the same worker slot. A supervisor may
\* have one outstanding attempt report (HorizonMaster._reclaim); h: it has held
\* that reservation (Hold).
Crash(i) ==
    /\ ~At(i,"idle") /\ Go(i,"idle")
    /\ report' \in {report, [n |-> worker[i].n, a |-> worker[i].a, r |-> worker[i].r,
                             h |-> FALSE]}
    /\ mark' = IF row = worker[i].n /\ mark = "" THEN "orphan" ELSE mark
    /\ Quiet /\ UNCHANGED <<redis, tries, row, retry, history>>

\* RedisQueue.reclaimReservation (script _reclaim), for a reported death.
Reclaim ==
    /\ report # Empty /\ report' = Empty
    /\ IF held /\ attempts = report.a /\ Mine(report) \* reclaim fence
       THEN /\ q' = "ready" /\ Check(report,IF report.r = 0 THEN "old" ELSE "reclaim")
       ELSE /\ UNCHANGED q /\ Quiet
    /\ UNCHANGED <<pops, base, res, worker, tries, table, retry, history>>

\* HorizonMaster._hold: once for a worker it kills for a timeout, before it
\* decides whether the job fails. The script is that of Extend. (Before the
\* kill, or on a reservation that has not run out, it is a stutter.)
Hold ==
    /\ report # Empty /\ ~report.h /\ q = "expired"
    /\ attempts = report.a /\ Mine(report) \* hold fence
    /\ q' = "held" /\ report' = [report EXCEPT !.h = TRUE]
    /\ Check(report,IF report.r = 0 THEN "old" ELSE "reclaim")
    /\ UNCHANGED <<pops, base, res, worker, tries, table, retry, history>>

\* RedisQueue.extend (script _touch). Failed calls and fresh-to-fresh are
\* stutters.
Extend(i) ==
    /\ At(i,"run") /\ Ran(i)
    /\ held /\ Same(i) \* touch fence
    /\ q' = "held" /\ Check(worker[i],Blame(i,"extend"))
    /\ UNCHANGED <<pops, base, res, worker, tries, report, table, retry, history>>

\* RedisQueue.release (script _release) from JobProcessor._release.
Release(i) ==
    /\ At(i,"run") /\ Ran(i) /\ Go(i,"idle")
    /\ IF held /\ Same(i) \* release fence
       THEN /\ q' \in {"ready","delayed"} /\ Check(worker[i],Blame(i,"release"))
       ELSE /\ UNCHANGED q /\ Quiet
    /\ UNCHANGED <<pops, base, res, tries, report, table, retry, history>>

\* The failure: JobProcessor._recordThenFinish and FailureRecord.write. A worker
\* of this version asks RedisQueue.owns, inserts, and when a record is there
\* already reads that, asks again and puts its own in the place of it. One of
\* 1.32 asks before it reads, and then deletes and inserts in two steps, or
\* keeps the record there is when the job did not run.
AsksFirst(i) == i \in Old \* order fence
Owns(i) ==
    /\ At(i,"run") \/ At(i,"recheck")
    /\ Go(i, IF ~Same(i) THEN "idle"
             ELSE IF At(i,"run") THEN "log"
             ELSE IF AsksFirst(i) THEN "find"
             ELSE IF worker[i].old = 0 THEN "log"
             ELSE "replace") \* step fence
    /\ Quiet /\ UNCHANGED <<redis, tries, report, table, retry, history>>

Locked == tx \in {"lock","sent"}
Write(i) ==
    /\ row' = worker[i].n /\ mark' = "" /\ Go(i,"remove")
    /\ alarm' = IF held /\ worker[i].n # pops THEN Blame(i,"staleLog") ELSE ""
\* DatabaseFailedJobProvider.log. The unique uuid waits for retry's DELETE.
Log(i) ==
    /\ At(i,"log") \/ At(i,"insert")
    /\ ~Locked
    /\ IF row = 0 THEN Write(i)
       ELSE /\ UNCHANGED table /\ Quiet
            /\ Go(i, IF At(i,"insert") THEN "idle"
                     ELSE IF AsksFirst(i) THEN "recheck" ELSE "find")
    /\ UNCHANGED <<redis, tries, report, retry, history>>

\* FailureRecord.earlier. A plain SELECT sees committed data.
FindEarlier(i) ==
    /\ At(i,"find")
    /\ worker' = [worker EXCEPT ![i] =
          IF row = 0 /\ i \in Old THEN Idle
          ELSE [@ EXCEPT !.old = row, !.pc =
             IF i \in Old THEN IF Ran(i) THEN "forget" ELSE "remove"
             ELSE IF ~AsksFirst(i) THEN "recheck"
             ELSE IF row = 0 THEN "log" ELSE "replace"]]
    /\ Quiet /\ UNCHANGED <<redis, tries, report, table, retry, history>>

\* FailureRecord.insteadOf: DatabaseFailedJobProvider.replace, a transaction
\* that deletes the earlier record by its id and inserts.
Replace(i) ==
    /\ At(i,"replace") /\ ~Locked
    /\ IF row \in {0, worker[i].old} THEN Write(i) \* new row fence
       ELSE /\ UNCHANGED table /\ Quiet /\ Go(i,"log")
    /\ UNCHANGED <<redis, tries, report, retry, history>>

\* JobProcessor._recordAgain of 1.32, before it inserts.
ForgetEarlier(i) ==
    /\ At(i,"forget") /\ ~Locked
    /\ IF row = worker[i].old THEN /\ row' = 0 /\ mark' = ""
       ELSE UNCHANGED table
    /\ Go(i,"insert") /\ Quiet
    /\ UNCHANGED <<redis, tries, report, retry, history>>

\* JobProcessor._finish -> RedisQueue.deleteOwned (script _delete), for waiting
\* jobs as well. Success is durable completion here, independent of later Dart
\* events or a lost delete reply. 1.32 did not look whether the removal of a
\* failed job was refused. "again" is the second time, after a lost reply.
Removing(i) == (At(i,"run") /\ Ran(i)) \/ At(i,"remove") \/ At(i,"again")
Remove(i) ==
    LET e == Enqueue(i)
    IN
    /\ q' = "gone" /\ success' = (At(i,"run") /\ e = base)
    /\ events' = events \cup {<<e,IF At(i,"run") THEN "done" ELSE "ended">>}
    /\ IF {<<e,"done">>,<<e,"ended">>} \cap events # {}
       THEN alarm' = Blame(i,"wonTwice")
       ELSE Check(worker[i],Blame(i,"delete"))
DeleteOwned(i) ==
    /\ Removing(i)
    /\ IF Same(i) \* delete fence
       THEN /\ Remove(i)
            /\ Go(i,IF At(i,"run") THEN "ok" ELSE "failed")
       ELSE /\ UNCHANGED <<q,success,events>>
            /\ alarm' = IF At(i,"remove") THEN Blame(i,"") ELSE ""
            /\ Go(i,IF At(i,"run") THEN "state"
                    ELSE IF At(i,"again") THEN "ask"
                    ELSE IF i \in Old THEN "failed"
                    ELSE "takeBack") \* refused fence
    /\ UNCHANGED <<pops, base, res, tries, report, table, retry>>

\* The same, and no reply: the script ran, or never did. A refusal that is lost
\* leaves what one that never ran does. The worker of a job that is done tells
\* nobody (JobProcessor.process throws); that of a failed one asks once more.
\* old = -1 is a ghost from here on: the removal was this worker's.
LostDelete(i) ==
    /\ Removing(i) /\ (IF At(i,"again") THEN "again" ELSE "removal") \in LostReplies
    /\ \E ran \in {TRUE, FALSE} :
         /\ IF ran THEN Same(i) /\ Remove(i)
            ELSE UNCHANGED <<q,success,events>> /\ Quiet
         /\ worker' = [worker EXCEPT ![i] =
               IF At(i,"run") THEN Idle
               ELSE [@ EXCEPT !.old = IF ran THEN -1 ELSE IF At(i,"again") THEN @ ELSE 0,
                              !.pc = IF At(i,"again") \/ i \in Old THEN "failed"
                                     ELSE "again"]] \* lost fence
         /\ mark' = IF worker'[i].pc = "failed" /\ row = worker[i].n THEN "doubt" ELSE mark
    /\ UNCHANGED <<pops, base, res, tries, report, row, retry>>

\* RedisQueue.reservationOf (script _state) from JobProcessor._finish: another
\* worker's, or gone. For a job that succeeded; and for a failed one after a
\* lost reply, where "gone" can be the work of the removal that had no answer.
Theirs(i) == attempts > worker[i].a \/ (attempts = worker[i].a /\ ~Mine(worker[i]))
ReservationOf(i) ==
    /\ At(i,"state") \/ At(i,"ask")
    /\ Go(i, IF At(i,"state") THEN IF Theirs(i) THEN "idle" ELSE "ok"
             ELSE IF Theirs(i) THEN "takeBack" ELSE "failed") \* gone fence
    /\ mark' = IF worker'[i].pc = "failed" /\ row = worker[i].n THEN "doubt" ELSE mark
    /\ alarm' = IF worker'[i].pc = "takeBack" /\ worker[i].old = -1 THEN "untold" ELSE ""
    /\ UNCHANGED <<redis, tries, report, row, retry, history>>
LostState(i) ==
    /\ At(i,"ask") /\ "again" \in LostReplies /\ Go(i,"failed")
    /\ mark' = IF row = worker[i].n THEN "doubt" ELSE mark
    /\ Quiet /\ UNCHANGED <<redis, tries, report, row, retry, history>>

\* FailureRecord.takeBack
TakeBack(i) ==
    /\ At(i,"takeBack") /\ ~Locked
    /\ IF row = worker[i].n \* own record fence
       THEN IF ~Last(i) \* last try fence
            THEN row' = 0 /\ mark' = ""
            ELSE UNCHANGED row /\ mark' = IF mark = "" THEN "kept" ELSE mark
       ELSE UNCHANGED table
    /\ Go(i,"idle") /\ Quiet \* silent fence
    /\ UNCHANGED <<redis, tries, report, retry, history>>

\* JobProcessed of _processHeld, the hook and JobFailed of _fail. Compare
\* within the original enqueue, even if the notification occurs after a retry.
Announce(i) ==
    LET e == Enqueue(i)
        has(what) == <<e,what>> \in events
    IN /\ At(i,"ok") \/ At(i,"failed")
       /\ events' = events \cup {<<e,worker[i].pc>>}
       /\ alarm' = IF At(i,"ok")
             THEN CASE has("ok") -> Blame(i,"twoOK")
                    [] has("ended") -> Blame(i,"lateOK")
                    [] OTHER -> ""
             ELSE CASE q # "gone" /\ base = e -> Blame(i,"notOver")
                    [] has("failed") -> Blame(i,"twoFailures")
                    [] has("done") -> Blame(i,"falseFailure")
                    [] has("ok") -> Blame(i,"afterOK")
                    [] OTHER -> ""
       /\ Go(i,"idle")
       /\ UNCHANGED <<redis, tries, report, table, retry, success>>

\* QueueManager.retryFailed and _push. Redis takes the branch with the record
\* in a transaction (_canPushWithin). Empty finds and commands with no effects stutter.
RetryFind ==
    /\ tx = "idle" /\ calls < MaxRetries /\ row # 0
    /\ cmd' = row /\ calls' = calls+1 /\ tx' = "read"
    /\ Quiet /\ UNCHANGED <<redis, worker, tries, report, table, history>>
RetryForget ==
    /\ tx = "read"
    /\ IF row = cmd THEN /\ tx' = "lock" /\ UNCHANGED cmd
       ELSE /\ tx' = "idle" /\ cmd' = 0
    /\ Quiet /\ UNCHANGED <<redis, worker, tries, report, table, calls, history>>

\* RedisQueue.push (script _push): 1 when it was pushed, 0 when it waits for
\* its first attempt, -1 (JobStillQueuedException, which rolls back) when it
\* was attempted.
RetryPush ==
    /\ tx = "lock"
    /\ IF q = "gone" \* push fence
       THEN /\ tx' = "sent" /\ UNCHANGED cmd
            /\ q' = "ready" /\ base' = pops /\ res' = 0
            /\ success' = FALSE /\ mark' = "pushed"
            /\ alarm' = IF q # "gone" THEN "overwrite"
                        ELSE IF mark = "pushed" THEN "twice" ELSE ""
       ELSE /\ IF attempts = 0 \* queued fence
               THEN tx' = "sent" /\ UNCHANGED cmd
               ELSE tx' = "idle" /\ cmd' = 0
            /\ UNCHANGED <<q,base,res,success,mark>> /\ Quiet
    /\ UNCHANGED <<worker, tries, report, pops, row, calls, events>>
Commit ==
    /\ tx = "sent" /\ tx' = "idle" /\ cmd' = 0
    /\ row' = 0 /\ mark' = ""
    /\ alarm' = IF mark = "pushed" THEN "" ELSE "noPush"
    /\ UNCHANGED <<redis, worker, tries, report, calls, history>>
Abort ==
    /\ tx # "idle" /\ tx' = "idle" /\ cmd' = 0
    /\ Quiet /\ UNCHANGED <<redis, worker, tries, report, table, calls, history>>
LostPushReplyOrCrash == tx = "sent" /\ Abort
EarlyAbort == tx # "sent" /\ Abort

Work(i) == Release(i) \/ Owns(i) \/ Log(i) \/ FindEarlier(i) \/ Replace(i)
           \/ ForgetEarlier(i) \/ DeleteOwned(i) \/ ReservationOf(i) \/ TakeBack(i)
           \/ Announce(i)
Poll == \E i \in Workers : PopReply(i)
Command == RetryForget \/ RetryPush \/ Commit
Next ==
    \/ Deadline \/ Reclaim \/ Hold \/ RetryFind \/ Command \/ EarlyAbort \/ LostPushReplyOrCrash
    \/ \E i \in Workers : PopReply(i) \/ LostPopReply(i) \/ Work(i) \/ Extend(i) \/ Crash(i)
                         \/ LostDelete(i) \/ LostState(i)
Spec == Init /\ [][Next]_vars

NoLoss == q # "gone" \/ row # 0 \/ success
\* Once nobody is busy with it, a record is that of a job that failed for good.
Settled ==
    row # 0 /\ mark = "" /\ tx = "idle" /\ (\A i \in Workers : worker[i].n # row)
    => q = "gone" /\ ~success
SingleWinner == alarm # "wonTwice"
OwnerDeletes == alarm # "delete"
OwnerReleases == alarm # "release"
OwnerExtends == alarm # "extend"
OwnReport == alarm # "reclaim"
SingleFailure == alarm # "twoFailures"
NoFalseFailure == alarm # "falseFailure"
\* JobFailed is of a job that has left the queue; and the worker that removed a
\* failed job tells it.
FailedIsOver == alarm # "notOver"
FailureIsTold == alarm # "untold"
SingleSuccess == alarm # "twoOK"
NoLateSuccess == alarm \notin {"lateOK","afterOK"}
OwnerRecords == alarm # "staleLog"
RetryAtMostOnce == alarm # "twice"
RetryAtLeastOnce == alarm # "noPush"
Guarded == alarm \notin {"mismatch","overwrite"}
Shape ==
    /\ q \in {"ready","delayed","due","held","expired","gone"}
    /\ base <= pops /\ pops <= MaxPops /\ calls <= MaxRetries /\ res <= pops
    /\ row \in 0..pops /\ mark \in {"","pushed","kept","orphan","doubt"}
    /\ (row = 0 => mark = "") /\ (Locked => row = cmd /\ row # 0)
    /\ \A i \in Workers : worker[i].n <= pops /\ worker[i].a <= worker[i].n
\* For a run with workers of 1.32: no step after one in which one of them does
\* what it was found to do wrong (TLC looks at the state after that one still).
OldFaultless == alarm' # "old" /\ \A i \in Old : worker'[i].pc # "forget"
\* And no second reservation while a worker takes its record back: one of 1.32
\* that finds the job out of tries counts on a record it finds.
PromptTakeBack == \A i \in Workers :
    worker'[i].pc = "takeBack" => pops' <= worker'[i].n + 1
MixedStep == OldFaultless /\ PromptTakeBack
NoOtherLoss == NoLoss \/ alarm = "old" \/ (\E i \in Workers :
    At(i,"takeBack") /\ pops > worker[i].n + 1)
SameTries == \A i, j \in Workers : tries[i] = tries[j]

\* Exclude only infinite tails that need another pop beyond the search
\* budget. Lost jobs (gone) remain eligible, including pure stuttering.
WouldPop == q \in {"ready","due","expired"} /\ (\E i \in Workers : At(i,"idle"))
WithinBound == []<>(pops < MaxPops \/ ~WouldPop)
Fair == WF_vars(Deadline) /\ WF_vars(Poll) /\ WF_vars(Command)
        /\ (\A i \in Workers : WF_vars(Work(i)))
LiveSpec == Spec /\ Fair /\ WithinBound
Ends == <>[](q = "gone" /\ (success \/ row # 0))
=============================================================================
