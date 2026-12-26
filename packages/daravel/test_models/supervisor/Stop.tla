-------------------------- MODULE Stop --------------------------
EXTENDS Integers
VARIABLES kind, phase, worker, swap, request, signals, reason, code, late
vars == <<kind,phase,worker,swap,request,signals,reason,code,late>>
parent == <<kind,phase,signals,reason,code>>
Open == phase = "open"
Stopping == phase \in {"grace","wait","kill"}
Init ==
    /\ kind \in {"process","isolate"} /\ phase = "open"
    /\ worker = "up" /\ swap = "idle" /\ request = "none"
    /\ signals = 0 /\ reason = "" /\ code = 0 /\ late = FALSE

\* ProcessSupervisor.swap -> _swap yields at executable and port checks.
Swap ==
    /\ kind = "process" /\ Open /\ swap = "idle"
    /\ swap' = "checking"
    /\ UNCHANGED <<parent,worker,request,late>>

\* ProcessSupervisor._swap -> _launch on the free port. The call, not
\* the delivery of its handle, counts as a start.
Launch ==
    /\ swap = "checking"
    /\ swap' = IF Open THEN "starting" ELSE "gone"
    /\ late' = (swap' = "starting" /\ ~Open)
    /\ UNCHANGED <<parent,worker,request>>

\* ProcessSupervisor._swap registers the child before checking for a stop.
Registered ==
    /\ swap = "starting"
    /\ swap' = IF Open THEN "probe" ELSE "retiring"
    /\ UNCHANGED <<parent,worker,request,late>>

\* ProcessSupervisor._swap on readiness or failure. Follow the original
\* worker and its one accepted request through retirement, or through
\* rollback. Only consider a successful flip with the old worker up.
Resolve ==
    /\ swap = "probe"
    /\ \/ /\ Open /\ worker = "up"
          /\ worker' = "draining" /\ swap' = "serving"
       \/ /\ swap' = "retiring" /\ UNCHANGED worker
    /\ UNCHANGED <<parent,request,late>>

\* ProcessSupervisor._retire and _onExit; the other child may also hang.
Retire ==
    /\ swap = "retiring" /\ swap' = "gone"
    /\ UNCHANGED <<parent,worker,request,late>>

\* ServerEngine request admission and release after writing the answer.
Accept ==
    /\ worker = "up" \/ (worker = "draining" /\ phase = "grace")
    /\ request = "none" /\ request' = "held"
    /\ UNCHANGED <<parent,worker,swap,late>>
Answer ==
    /\ request = "held" /\ request' = "answered"
    /\ UNCHANGED <<parent,worker,swap,late>>

\* Supervisor._onWorkerExit or ProcessSupervisor._onExit. An unexpected
\* death before stop can cause backoff or reach the crash limit.
Exit ==
    /\ worker \in {"up","draining"}
    /\ request' = IF request = "held" THEN "crashed" ELSE request
    /\ IF Open /\ worker = "up" /\ swap # "serving"
       THEN worker' \in (IF swap \in {"idle","gone"} THEN {"backoff","loop"}
                         ELSE {"backoff"})
       ELSE worker' = "gone"
    /\ UNCHANGED <<parent,swap,late>>

\* _respawn checks stopping again after a port probe (process), or
\* _spawn requests a paused isolate synchronously.
Respawn ==
    /\ worker = "backoff" /\ Open
    /\ worker' = "starting" /\ late' = ~Open
    /\ UNCHANGED <<parent,swap,request>>

\* Supervisor._spawn kills a paused isolate before resume if stopping.
\* ProcessSupervisor._spawn drains a process that started before stop.
Started ==
    /\ worker = "starting"
    /\ worker' = IF Open THEN "up" ELSE IF kind = "isolate" THEN "gone"
                ELSE IF phase = "done" THEN "gone" ELSE "draining"
    /\ UNCHANGED <<parent,swap,request,late>>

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
    /\ UNCHANGED <<kind,request,late>>

\* _onSignal again while still watched (idempotent), or the operating
\* system ends the process after stop cancels the signal subscriptions.
Second ==
    /\ Stopping /\ signals = 1 /\ signals' = 2
    /\ \/ /\ phase' = "forced"
          /\ request' = IF request = "held" THEN "forced" ELSE request
       \/ UNCHANGED <<phase,request>>
    /\ UNCHANGED <<kind,worker,swap,reason,code,late>>

\* ServerEngine._drain waits for _idle. A silent worker need never take
\* this transition. Shutdown expiry is separately represented by Tick.
Drained ==
    /\ worker = "draining" /\ request # "held" /\ worker' = "gone"
    /\ request' = IF request = "held" THEN "dropped" ELSE request
    /\ UNCHANGED <<parent,swap,late>>

\* stop deadline stages: through grace, through shutdown + 2s, and
\* Supervisor's additional 2s waiting for the killed isolate to exit.
Tick ==
    /\ Stopping
    /\ phase' = CASE phase = "grace" -> "wait"
                  [] phase = "wait" /\ kind = "isolate" -> "kill"
                  [] OTHER -> "done"
    /\ request' = IF phase # "grace" /\ request = "held" THEN "timeout" ELSE request
    /\ UNCHANGED <<kind,worker,swap,signals,reason,code,late>>

\* Supervisor._checkAllStopped or ProcessSupervisor._finishIfStopped.
\* No process is tracked during preflight.
Finish ==
    /\ Stopping /\ worker = "gone" /\ swap \in {"idle","checking","gone"}
    /\ phase' = "done"
    /\ UNCHANGED <<kind,worker,swap,request,signals,reason,code,late>>

Next == phase # "forced" /\
    (Swap \/ Launch \/ Registered \/ Resolve \/ Retire \/ Accept \/ Answer
     \/ Exit \/ Respawn \/ Started \/ StopNow \/ Second \/ Drained \/ Tick \/ Finish)
Spec == Init /\ [][Next]_vars
NoLateStart == ~late
Kept == request # "dropped" /\ (phase = "done" => request # "held")
ExitCode == (code = 1) = (reason = "loop")
LiveSpec == Spec /\ WF_vars(Tick)
Stops == Stopping ~> (phase \in {"done","forced"})
=================================================================
