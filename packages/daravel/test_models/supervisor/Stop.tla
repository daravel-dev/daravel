-------------------------- MODULE Stop --------------------------
EXTENDS Integers
VARIABLES kind, phase, worker, swap, moved, request, signals, reason, code,
          crash, late, tells, lost, rough
vars == <<kind,phase,worker,swap,moved,request,signals,reason,code,crash,late,
          tells,lost,rough>>
parent == <<kind,phase,signals,reason,tells>>
result == <<code,crash,lost,rough>>
Open == phase = "open"
Stopping == phase \in {"grace","wait","kill"}
Init ==
    /\ kind \in {"process","isolate"} /\ phase = "open"
    /\ worker = "up" /\ swap = "idle" /\ moved = FALSE /\ request = "none"
    /\ signals = 0 /\ reason = "" /\ code = 0 /\ crash = FALSE /\ late = FALSE
    /\ tells \in BOOLEAN /\ lost = FALSE /\ rough = FALSE

\* The ways to end without having drained. A process has a status: above 0
\* after a crash, below 0 when a signal ended it, as the kill of one whose
\* time is over does. An isolate has none, but the supervisor knows which
\* ones it killed: those that were still there in the phase "kill".
\* A process that did not hear signals yet ends of the SIGTERM of the stop
\* itself ("deaf"). It hears them before it listens, so it has served nothing,
\* and is as good as drained; [young] is that it may be one of those.
Ways(young) == CASE kind = "process" ->
                      {"crash","signal"} \cup (IF young THEN {"deaf"} ELSE {})
                 [] phase = "kill"   -> {"killed"}
                 [] OTHER            -> {"crash"}

\* 13 says that the stop cut work off, where SHUTDOWN_REPORT_FORCED asks for
\* it (tells). A crash says more: 1 stays.
CutOff(c) == IF tells /\ c = 0 THEN 13 ELSE c

\* What a stop makes of a worker that ended in one of these ways. It serves
\* when no swap has replaced it, and the new one of a swap from the switch
\* on. [crash] is that such a one crashed, [code] what _onExit (process) and
\* _onWorkerExit (isolate) make of it. After the stop the code is given.
\* One that a swap has replaced, or has not switched to yet, may have
\* requests as well: the proxy lists both ports. [lost] is that the stop cost
\* the request that this follows, [rough] that some worker did not end by
\* draining.
Ended(serves, way, held) ==
    /\ crash' = (crash \/ (Stopping /\ serves /\ way = "crash"))
    /\ lost' = (lost \/ (Stopping /\ held))
    /\ rough' = (rough \/ (Stopping /\ way # "deaf"))
    /\ code' = IF ~Stopping \/ way = "deaf" THEN code
               ELSE IF (IF kind = "process"
                          THEN serves /\ way # "signal"
                          ELSE way # "killed")
                 THEN 1 ELSE CutOff(code)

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

\* ProcessSupervisor._launched gives a start up that takes too long: the swap
\* is over, and nothing was switched.
GiveUp ==
    /\ swap = "starting" /\ Open
    /\ swap' = "givenup"
    /\ UNCHANGED <<parent,result,worker,moved,request,late>>

\* ProcessSupervisor._swap registers the child before checking for a stop.
\* One that comes after its start was given up is retired (_retireLate).
Registered ==
    /\ swap \in {"starting","givenup"}
    /\ swap' = IF Open /\ swap = "starting" THEN "probe" ELSE "retiring"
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
\* It drains, or ends as Exit does.
Retire ==
    /\ swap = "retiring" /\ swap' = "gone"
    /\ \/ UNCHANGED result
       \/ \E way \in Ways(~moved) : Ended(moved, way, FALSE)
    /\ UNCHANGED <<parent,worker,moved,request,late>>

\* ServerEngine request admission and release after writing the answer. One in
\* the event loop's line is held too, and refused or let in when its turn comes.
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
       THEN worker' \in (IF swap \in {"idle","gone","givenup"}
                         THEN {"backoff","loop"} ELSE {"backoff"})
       ELSE worker' = "gone"
    /\ \E way \in Ways(worker = "draining" /\ ~moved /\ request = "none") :
         Ended(~moved, way, request = "held")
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
    /\ UNCHANGED <<kind,moved,request,crash,late,tells,lost,rough>>

\* _onSignal again while still watched (idempotent), or the operating
\* system ends the process after stop cancels the signal subscriptions.
Second ==
    /\ Stopping /\ signals = 1 /\ signals' = 2
    /\ \/ /\ phase' = "forced"
          /\ request' = IF request = "held" THEN "forced" ELSE request
       \/ UNCHANGED <<phase,request>>
    /\ UNCHANGED <<kind,result,worker,swap,moved,reason,late,tells>>

\* ServerEngine._drain waits for _idle, which comes once nobody is in flight or
\* in line any more. A silent worker need never take this transition. Shutdown
\* expiry is separately represented by Tick, and one that is told to die then
\* ends as Exit has it.
Drained ==
    /\ worker = "draining" /\ request # "held" /\ worker' = "gone"
    /\ request # "timeout"
    /\ request' = IF request = "held" THEN "dropped" ELSE request
    /\ UNCHANGED <<parent,result,swap,moved,late>>

\* ServerEngine._drain gives up what is still in progress at the limit of its
\* own drain, and the worker ends by itself: a process with 13 where that is
\* asked for, an isolate with a census that says so. The drain of one that a
\* swap has replaced began at the swap, so its limit can come at any time.
Cut ==
    /\ worker = "draining" /\ request = "held"
    /\ moved \/ phase \in {"wait","kill"}
    /\ worker' = "gone" /\ request' = "timeout"
    /\ lost' = (lost \/ Stopping) /\ rough' = (rough \/ Stopping)
    /\ code' = IF Stopping THEN CutOff(code) ELSE code
    /\ UNCHANGED <<parent,crash,swap,moved,late>>

\* stop deadline stages: through grace, through shutdown + 2s, and
\* Supervisor's additional 2s waiting for the killed isolate to exit. What is
\* still there at the end was killed, whether its end was seen or not.
Left == worker = "draining" \/ swap \in {"probe","retiring"}
Tick ==
    /\ Stopping
    /\ phase' = CASE phase = "grace" -> "wait"
                  [] phase = "wait" /\ kind = "isolate" -> "kill"
                  [] OTHER -> "done"
    /\ request' = IF phase # "grace" /\ request = "held" THEN "timeout" ELSE request
    /\ lost' = (lost \/ request' # request)
    /\ rough' = (rough \/ (phase' = "done" /\ worker = "draining")
                       \/ (phase' = "done" /\ swap = "retiring")
                       \/ (phase' = "done" /\ swap = "probe"))
    /\ code' = IF phase' = "done" /\ Left THEN CutOff(code) ELSE code
    /\ UNCHANGED <<kind,crash,worker,swap,moved,signals,reason,late,tells>>

\* Supervisor._checkAllStopped or ProcessSupervisor._finishIfStopped.
\* No process is tracked during preflight.
Finish ==
    /\ Stopping /\ worker = "gone" /\ swap \in {"idle","checking","gone"}
    /\ phase' = "done"
    /\ UNCHANGED <<kind,result,worker,swap,moved,request,signals,reason,late,tells>>

Next == phase # "forced" /\
    (Swap \/ Launch \/ GiveUp \/ Registered \/ Resolve \/ Retire \/ Accept
     \/ Answer \/ Exit \/ Respawn \/ Started \/ StopNow \/ Second \/ Drained \/ Cut \/ Tick
     \/ Finish)
Spec == Init /\ [][Next]_vars
NoLateStart == ~late
Kept == request # "dropped" /\ (phase = "done" => request # "held")
ExitCode == (code = 1) = (reason = "loop" \/ crash)
\* 13 only where it is asked for, and not when all drained; and there a stop
\* that cost a request, or that not all drained in, does not end with 0.
Told == /\ code = 13 => tells /\ rough
        /\ (phase = "done" /\ tells /\ (lost \/ rough)) => code # 0
LiveSpec == Spec /\ WF_vars(Tick)
Stops == Stopping ~> (phase \in {"done","forced"})
=================================================================
