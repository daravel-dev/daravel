-------------------------- MODULE Stop --------------------------
EXTENDS Integers
VARIABLES kind, phase, worker, swap, moved, request, signals, reason, code,
          crash, late
vars == <<kind,phase,worker,swap,moved,request,signals,reason,code,crash,late>>
parent == <<kind,phase,signals,reason>>
result == <<code,crash>>
Open == phase = "open"
Stopping == phase \in {"grace","wait","kill"}
Init ==
    /\ kind \in {"process","isolate"} /\ phase = "open"
    /\ worker = "up" /\ swap = "idle" /\ moved = FALSE /\ request = "none"
    /\ signals = 0 /\ reason = "" /\ code = 0 /\ crash = FALSE /\ late = FALSE

\* The ways to end without having drained. A process has a status: above 0
\* after a crash, below 0 when a signal ended it, as the kill of one whose
\* time is over does. An isolate has none, but the supervisor knows which
\* ones it killed: those that were still there in the phase "kill".
Ways == CASE kind = "process" -> {"crash","signal"}
          [] phase = "kill"   -> {"killed"}
          [] OTHER            -> {"crash"}

\* What a stop makes of a worker that ended in one of these ways. It serves
\* when no swap has replaced it, and the new one of a swap from the switch
\* on. [crash] is what happened, [code] what _onExit (process) and
\* _onWorkerExit (isolate) make of it. After the stop the code is given.
Ended(serves, way) ==
    /\ crash' = (crash \/ (Stopping /\ serves /\ way = "crash"))
    /\ code' = IF Stopping /\ (IF kind = "process"
                                 THEN serves /\ way # "signal"
                                 ELSE way # "killed")
                 THEN 1 ELSE code

\* ProcessSupervisor.swap -> _swap yields at executable and port checks.
Swap ==
    /\ kind = "process" /\ Open /\ swap = "idle"
    /\ swap' = "checking"
    /\ UNCHANGED <<parent,result,worker,moved,request,late>>

\* ProcessSupervisor._swap -> _launch on the free port. The call, not
\* the delivery of its handle, counts as a start.
Launch ==
    /\ swap = "checking"
    /\ swap' = IF Open THEN "starting" ELSE "gone"
    /\ late' = (swap' = "starting" /\ ~Open)
    /\ UNCHANGED <<parent,result,worker,moved,request>>

\* ProcessSupervisor._swap registers the child before checking for a stop.
Registered ==
    /\ swap = "starting"
    /\ swap' = IF Open THEN "probe" ELSE "retiring"
    /\ UNCHANGED <<parent,result,worker,moved,request,late>>

\* ProcessSupervisor._swap on readiness or failure. Follow the original
\* worker and its one accepted request through retirement, or through
\* rollback. Only consider a successful flip with the old worker up.
Resolve ==
    /\ swap = "probe"
    /\ \/ /\ Open /\ worker = "up" /\ moved' = TRUE
          /\ worker' = "draining" /\ swap' = "serving"
       \/ /\ swap' = "retiring" /\ UNCHANGED <<worker,moved>>
    /\ UNCHANGED <<parent,result,request,late>>

\* ProcessSupervisor._retire and _onExit; the other child may also hang.
\* It drains, or ends as Exit does: that counts in a stop once it serves.
Retire ==
    /\ swap = "retiring" /\ swap' = "gone"
    /\ \/ UNCHANGED result
       \/ \E way \in Ways : Ended(moved, way)
    /\ UNCHANGED <<parent,worker,moved,request,late>>

\* ServerEngine request admission and release after writing the answer.
Accept ==
    /\ worker = "up" \/ (worker = "draining" /\ phase = "grace")
    /\ request = "none" /\ request' = "held"
    /\ UNCHANGED <<parent,result,worker,swap,moved,late>>
Answer ==
    /\ request = "held" /\ request' = "answered"
    /\ UNCHANGED <<parent,result,worker,swap,moved,late>>

\* Supervisor._onWorkerExit or ProcessSupervisor._onExit. An unexpected
\* death before stop can cause backoff or reach the crash limit.
Exit ==
    /\ worker \in {"up","draining"}
    /\ request' = IF request = "held" THEN "crashed" ELSE request
    /\ IF Open /\ worker = "up" /\ swap # "serving"
       THEN worker' \in (IF swap \in {"idle","gone"} THEN {"backoff","loop"}
                         ELSE {"backoff"})
       ELSE worker' = "gone"
    /\ \E way \in Ways : Ended(~moved, way)
    /\ UNCHANGED <<parent,swap,moved,late>>

\* _respawn checks stopping again after a port probe (process), or
\* _spawn requests a paused isolate synchronously.
Respawn ==
    /\ worker = "backoff" /\ Open
    /\ worker' = "starting" /\ late' = ~Open
    /\ UNCHANGED <<parent,result,swap,moved,request>>

\* Supervisor._spawn kills a paused isolate before resume if stopping.
\* ProcessSupervisor._spawn drains a process that started before stop.
Started ==
    /\ worker = "starting"
    /\ worker' = IF Open THEN "up" ELSE IF kind = "isolate" THEN "gone"
                ELSE IF phase = "done" THEN "gone" ELSE "draining"
    /\ UNCHANGED <<parent,result,swap,moved,request,late>>

\* _onSignal -> stop, or crash loop with no other worker serving.
StopNow ==
    /\ Open /\ phase' = "grace"
    /\ reason' = IF worker = "loop" THEN "loop" ELSE "signal"
    /\ code' = IF worker = "loop" THEN 1 ELSE 0
    /\ signals' = IF worker = "loop" THEN 0 ELSE 1
    /\ worker' = CASE worker = "up" -> "draining"
                   [] worker \in {"loop","backoff"} -> "gone"
                   [] OTHER -> worker
    /\ swap' = IF swap = "serving" THEN "retiring" ELSE swap
    /\ UNCHANGED <<kind,moved,request,crash,late>>

\* _onSignal again while still watched (idempotent), or the operating
\* system ends the process after stop cancels the signal subscriptions.
Second ==
    /\ Stopping /\ signals = 1 /\ signals' = 2
    /\ \/ /\ phase' = "forced"
          /\ request' = IF request = "held" THEN "forced" ELSE request
       \/ UNCHANGED <<phase,request>>
    /\ UNCHANGED <<kind,result,worker,swap,moved,reason,late>>

\* ServerEngine._drain waits for _idle. A silent worker need never take
\* this transition. Shutdown expiry is separately represented by Tick.
Drained ==
    /\ worker = "draining" /\ request # "held" /\ worker' = "gone"
    /\ request' = IF request = "held" THEN "dropped" ELSE request
    /\ UNCHANGED <<parent,result,swap,moved,late>>

\* stop deadline stages: through grace, through shutdown + 2s, and
\* Supervisor's additional 2s waiting for the killed isolate to exit.
Tick ==
    /\ Stopping
    /\ phase' = CASE phase = "grace" -> "wait"
                  [] phase = "wait" /\ kind = "isolate" -> "kill"
                  [] OTHER -> "done"
    /\ request' = IF phase # "grace" /\ request = "held" THEN "timeout" ELSE request
    /\ UNCHANGED <<kind,result,worker,swap,moved,signals,reason,late>>

\* Supervisor._checkAllStopped or ProcessSupervisor._finishIfStopped.
\* No process is tracked during preflight.
Finish ==
    /\ Stopping /\ worker = "gone" /\ swap \in {"idle","checking","gone"}
    /\ phase' = "done"
    /\ UNCHANGED <<kind,result,worker,swap,moved,request,signals,reason,late>>

Next == phase # "forced" /\
    (Swap \/ Launch \/ Registered \/ Resolve \/ Retire \/ Accept \/ Answer
     \/ Exit \/ Respawn \/ Started \/ StopNow \/ Second \/ Drained \/ Tick \/ Finish)
Spec == Init /\ [][Next]_vars
NoLateStart == ~late
Kept == request # "dropped" /\ (phase = "done" => request # "held")
ExitCode == (code = 1) = (reason = "loop" \/ crash)
LiveSpec == Spec /\ WF_vars(Tick)
Stops == Stopping ~> (phase \in {"done","forced"})
=================================================================
