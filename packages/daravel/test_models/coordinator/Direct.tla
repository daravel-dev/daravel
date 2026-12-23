------------------------------- MODULE Direct -------------------------------
(* One attempt of worker A, sent at 0, for a limit of 1. Samples of the time:
   0, 50 (its timeout), 60, 5000 (lateGrantTimeout), 5010 ms. B's attempts
   take one step. Modes: a long window, for a limit that fails closed or open;
   a window as short as the timeout; a lease. *)
EXTENDS Naturals
VARIABLES mode, t, full, passes, req, caller, late
Init ==
  /\ mode \in {"closed","open","short","lease"}
  /\ t = 0 /\ full = FALSE /\ passes = 0 /\ req = "port" /\ caller = "waiting"
  /\ late = FALSE
Tick ==
  /\ t < (IF mode = "short" THEN 1 ELSE 4) /\ t' = t+1
  /\ IF mode = "short" THEN full' = FALSE /\ passes' = 0
     ELSE UNCHANGED <<full,passes>>
  /\ UNCHANGED <<mode,req,caller,late>>

\* Coordinator._expiredNow, then the service. Refusals are left out.
serve ==
  /\ req = "port" /\ ~full
  /\ t < 1 \* deadline fence
  /\ full' = TRUE /\ req' = "yes" /\ late' = (caller # "waiting")
  /\ UNCHANGED <<mode,t,passes,caller>>
serveB ==
  /\ ~full /\ mode # "lease"
  /\ full' = TRUE /\ passes' = passes+1
  /\ UNCHANGED <<mode,t,req,caller,late>>

\* The timeout of the call; for a lease the late answer is waited for.
giveUp ==
  /\ caller = "waiting" /\ t >= 1
  /\ caller' = IF mode = "lease" THEN "lateGrant" ELSE "gone"
  /\ passes' = IF mode = "open" THEN passes+1 ELSE passes
  /\ UNCHANGED <<mode,t,req,full,late>>
giveUpLate ==
  /\ caller = "lateGrant" /\ t >= 3 /\ caller' = "gone"
  /\ UNCHANGED <<mode,t,req,full,late,passes>>
answer ==
  /\ req = "yes" /\ caller # "gone"
  /\ req' = "done" /\ caller' = "done"
  /\ passes' = IF caller = "waiting" THEN passes+1 ELSE passes
  /\ full' = (caller = "waiting" /\ full) \* a late grant goes back whole
  /\ UNCHANGED <<mode,t,late>>
Next == Tick \/ serve \/ serveB \/ giveUp \/ giveUpLate \/ answer

NothingLate == ~late
Closed == mode \in {"closed","lease"} => passes <= 1
Degraded == mode = "open" => passes <= 1
DirectAnswer == mode = "short" => passes <= 1
LostGrant == ~(mode = "lease" /\ caller = "gone" /\ full /\ req = "yes")
=============================================================================
