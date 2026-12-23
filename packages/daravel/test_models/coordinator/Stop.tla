-------------------------------- MODULE Stop --------------------------------
(* Supervisor.stop with two workers. The second may be on its way back. One
   write is put off in the coordinator. slow: an isolate stands in a native
   call, or a spawn hangs, for longer than Supervisor._killAllowance. *)
EXTENDS Naturals
VARIABLES silent, slow, stage, w, queued, appliedLate, resumedLate
vars == <<silent,slow,stage,w,queued,appliedLate,resumedLate>>
Slots == 1..2
Empty == [i \in Slots |-> "gone"]
Init ==
  /\ silent \in BOOLEAN /\ slow \in BOOLEAN
  /\ stage = "run" /\ w \in {<<"ready","roll">>, <<"ready","backoff">>}
  /\ queued \in BOOLEAN /\ appliedLate = FALSE /\ resumedLate = FALSE
update(i,to) ==
  /\ w' = [w EXCEPT ![i] = to]
  /\ UNCHANGED <<silent,slow,stage,queued,appliedLate,resumedLate>>
respawn == stage = "run" /\ w[2] \in {"roll","backoff"} /\ update(2,"spawning")
spawned ==
  LET resume == stage = "run" \* paused fence
  IN /\ w[2] = "spawning"
     /\ w' = [w EXCEPT ![2] = IF resume THEN "boot" ELSE "gone"]
     /\ resumedLate' = (resume /\ stage # "run")
     /\ UNCHANGED <<silent,slow,stage,queued,appliedLate>>
ready == w[2] = "boot" /\ update(2,IF stage = "run" THEN "ready" ELSE "drain")
stop ==
  /\ stage = "run" /\ stage' = "stop"
  /\ w' = [i \in Slots |-> CASE w[i] \in {"ready","roll"} -> "drain"
                          [] w[i] = "backoff" -> "gone"
                          [] OTHER -> w[i]]
  /\ UNCHANGED <<silent,slow,queued,appliedLate,resumedLate>>
hook(i) == w[i] = "drain" /\ update(i,"hook")
answer(i) == ~silent /\ stage = "stop" /\ w[i] = "hook" /\ update(i,"closing")
timeout(i) == w[i] = "hook" /\ update(i,"closing")
exit(i) == w[i] \in {"closing","killing"} /\ update(i,"gone")
\* The shutdown deadline. A kill is a request: the exit comes later.
deadline ==
  /\ stage = "stop" /\ w # Empty /\ stage' = "kill"
  /\ w' = [i \in Slots |-> IF w[i] \in {"gone","spawning"} THEN w[i] ELSE "killing"]
  /\ UNCHANGED <<silent,slow,queued,appliedLate,resumedLate>>
\* The last exit, or the end of the allowance, closes the coordinator.
finish ==
  /\ stage \in {"stop","kill"}
  /\ w = Empty \/ (stage = "kill" /\ slow) \* exit fence
  /\ stage' = "closed"
  /\ queued' = FALSE \* queue fence
  /\ UNCHANGED <<silent,slow,w,appliedLate,resumedLate>>
completeDone ==
  /\ stage = "closed" /\ stage' = "done"
  /\ UNCHANGED <<silent,slow,w,queued,appliedLate,resumedLate>>
drain ==
  /\ queued /\ queued' = FALSE /\ appliedLate' = (stage \in {"closed","done"})
  /\ UNCHANGED <<silent,slow,stage,w,resumedLate>>
Worker == \E i \in Slots : hook(i) \/ answer(i) \/ timeout(i) \/ exit(i)
Next == respawn \/ spawned \/ ready \/ stop \/ Worker \/ deadline \/ finish \/ completeDone \/ drain
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Ends == <>(stage = "done" /\ w = Empty /\ ~queued)
NoResume == ~resumedLate
DoneEmpty == stage = "done" /\ ~slow => w = Empty
NoLateWrite == ~appliedLate
SlowEnd == stage = "done" => w = Empty
=============================================================================
