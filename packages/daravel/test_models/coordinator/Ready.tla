------------------------------- MODULE Ready -------------------------------
(* The last message of a worker's isolate, and the isolate that takes its
   place under the same number (Supervisor._spawn). *)
EXTENDS Naturals
VARIABLES gen, old, exited, waiting, control, restarting, failed, drained
Init ==
  /\ gen = 1 /\ exited = FALSE /\ waiting = FALSE /\ control = 0
  /\ old \in {"ready","restarting","failed","drained","none"}
  /\ restarting = FALSE /\ failed = FALSE /\ drained = FALSE
\* The exit message is behind all the others of the isolate.
exit ==
  /\ ~exited /\ exited' = TRUE
  /\ old = "none" \* exit fence
  /\ UNCHANGED <<gen,old,waiting,control,restarting,failed,drained>>
spawn ==
  /\ gen = 1 /\ exited /\ gen' = 2 /\ waiting' = TRUE
  /\ restarting' = FALSE /\ drained' = FALSE
  /\ UNCHANGED <<old,exited,control,failed>>
onMessage ==
  /\ old # "none" /\ old' = "none"
  /\ control' = IF old = "ready" /\ waiting THEN 1 ELSE control
  /\ restarting' = (restarting \/ old = "restarting")
  /\ failed' = (old = "failed" /\ waiting)
  /\ drained' = (old = "drained" /\ gen = 1)
  /\ waiting' = (waiting /\ old # "ready" /\ ~failed')
  /\ UNCHANGED <<gen,exited>>
workerReady ==
  /\ waiting /\ control' = 2 /\ waiting' = FALSE
  /\ UNCHANGED <<gen,old,exited,restarting,failed,drained>>
Next == exit \/ spawn \/ onMessage \/ workerReady
Generation == gen = 2 => ~drained /\ ~failed /\ control # 1 /\ ~restarting
=============================================================================
