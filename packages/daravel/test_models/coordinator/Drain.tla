------------------------------- MODULE Drain -------------------------------
(* Bulk calls that were put off, and normal ones that never stop coming. Four
   stands for the 64 calls of a turn (Coordinator.drainBatch), one place of
   them for the share of the bulk calls. *)
EXTENDS Naturals
VARIABLES normal, bulk
vars == <<normal,bulk>>
Min(a,b) == IF a < b THEN a ELSE b
Init == normal = 0 /\ bulk \in 1..3
defer == normal < 4 /\ normal' = 4 /\ UNCHANGED bulk
drain ==
  LET share == 1 \* share fence
      b == IF 4-normal > share THEN Min(bulk, 4-normal) ELSE Min(bulk, share)
  IN /\ normal > 0 \/ bulk > 0
     /\ bulk' = bulk-b /\ normal' = normal - Min(normal, 4-b)
Next == defer \/ drain
Spec == Init /\ [][Next]_vars /\ WF_vars(drain)
Served == <>(bulk = 0)
=============================================================================
