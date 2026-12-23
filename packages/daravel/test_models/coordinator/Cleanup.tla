------------------------------ MODULE Cleanup ------------------------------
(* The last call of a worker that ends, and what is left of the worker.
   ordered: it ran, and ends. boot: it was not ready in time and is killed.
   evict: its name went from the peers (more than Coordinator.maxPeers).
   untagged: a service that does not say which worker registered. *)
EXTENDS Naturals
VARIABLES path, kind, pc, life, peer, record, t, ends, ghost
vars == <<path,kind,pc,life,peer,record,t,ends,ghost>>
Registrations == {"join","subscribe","open","report"}
Init ==
  /\ path \in {"ordered","boot","evict","untagged"}
  /\ kind \in Registrations \cup {"lock","lease","put","publish"}
  /\ (path = "untagged" => kind \in {"join","subscribe","open"})
  /\ pc = "port" /\ life = "up" /\ peer = "name" /\ record = FALSE
  /\ t = 0 /\ ends = 2 /\ ghost = FALSE
Tagged == kind \in Registrations /\ path # "untagged"
evictPeer ==
  /\ path = "evict" /\ pc = "port" /\ life = "up" /\ peer = "name"
  /\ peer' = "none" /\ UNCHANGED <<path,kind,pc,life,record,t,ends,ghost>>
route ==
  /\ pc = "port"
  /\ pc' = IF kind \in {"lease","lock"} THEN "served" ELSE "deferred"
  /\ ends' = IF pc' = "served" THEN t+2 ELSE ends
  /\ peer' = IF peer = "none" THEN "port" ELSE peer
  /\ UNCHANGED <<path,kind,life,record,t,ghost>>
\* A write to the cache has a deadline, here 2.
serveDeferred ==
  /\ pc = "deferred" /\ pc' = "served"
  /\ LET dropped == kind = "put" /\ t >= ends \* write fence
     IN ghost' = (life = "dead" /\ kind = "put" /\ ~dropped)
  /\ record' = (kind \in Registrations)
  /\ UNCHANGED <<path,kind,life,peer,t,ends>>
\* Supervisor: the ready timeout passed.
kill ==
  /\ path = "boot" /\ life = "up" /\ life' = "killed"
  /\ UNCHANGED <<path,kind,pc,peer,record,t,ends,ghost>>
\* Supervisor._forget on the exit message, which is behind all that the
\* isolate sent (one queue for all the ports of an isolate).
forgetWorker ==
  LET drop == pc = "deferred" /\ Tagged \* queued fence
      ended == pc # "port" \* exit fence
  IN /\ life = IF path = "boot" THEN "killed" ELSE "up"
     /\ ended
     /\ life' = "dead"
     /\ LET called == TRUE \* boot fence
        IN IF called THEN
             /\ pc' = IF drop THEN "dropped" ELSE pc
             /\ peer' = IF peer = "name" THEN "none" ELSE peer
             /\ record' = (record /\ ~Tagged)
           ELSE UNCHANGED <<pc,peer,record>>
     /\ UNCHANGED <<path,kind,t,ends,ghost>>
Tick ==
  /\ t < 4 /\ (pc = "port" => t < 2) /\ t' = t+1
  /\ UNCHANGED <<path,kind,pc,life,peer,record,ends,ghost>>
Next == evictPeer \/ route \/ serveDeferred \/ kill \/ forgetWorker \/ Tick
Spec == Init /\ [][Next]_vars /\ WF_vars(Tick) /\ WF_vars(route) /\ WF_vars(serveDeferred)
Purged == path \in {"ordered","boot"} /\ life = "dead" =>
          ~record /\ peer = "none" /\ ~(Tagged /\ pc \in {"port","deferred"})
OldWrite == [][ghost' /\ ~ghost => t < 2]_vars
FiniteHold == (life = "dead") ~> (t >= ends /\ pc # "deferred" /\ pc # "port")
Orphan == path = "untagged" /\ life = "dead" => ~record
HealthPeer == path = "evict" /\ life = "dead" => peer = "none"
NoGhost == ~ghost
=============================================================================
