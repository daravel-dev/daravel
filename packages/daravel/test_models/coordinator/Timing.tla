------------------------------- MODULE Timing -------------------------------
(* Which reading of the clock a decision is made with. One tick is 20 ms.
   held: a lease that ends at 2. blocked: a key whose window ends at 3, with a
   blockedCacheTtl that is longer. call: a call with a timeout of 2, sent
   at 0. *)
EXTENDS Naturals
VARIABLES mode, t, pc, stamp, expired, gone, late
Init ==
  /\ mode \in {"held","blocked","call"} /\ t = 0
  /\ pc = CASE mode = "held" -> "read" [] mode = "blocked" -> "ask"
            [] OTHER -> "send"
  /\ stamp = 0 /\ expired = FALSE /\ gone = FALSE /\ late = FALSE
Tick ==
  /\ t < 4 /\ t' = t+1 /\ UNCHANGED <<mode,pc,stamp,expired,gone,late>>

\* _attempt reads the time and spends the hit in one run of the isolate; the
\* leases that ran out are given back after that.
read ==
  /\ pc = "read" /\ stamp' = t
  /\ LET sweepFirst == FALSE \* sweep fence
     IN IF sweepFirst THEN pc' = "sweep" /\ UNCHANGED expired
        ELSE /\ pc' = IF t < 2 THEN "spent" ELSE "retired"
             /\ expired' = (t >= 2 /\ pc' = "spent")
  /\ UNCHANGED <<mode,t,gone,late>>
spendAfterSweep ==
  /\ pc = "sweep" /\ pc' = IF stamp < 2 THEN "spent" ELSE "retired"
  /\ expired' = (t >= 2 /\ pc' = "spent") /\ UNCHANGED <<mode,t,stamp,gone,late>>

\* A refusal carries the end of the window. The time left is worked out as the
\* answer comes.
refused ==
  /\ pc = "ask" /\ t < 3 /\ pc' = "answer" /\ UNCHANGED <<mode,t,stamp,expired,gone,late>>
block ==
  /\ pc = "answer" /\ pc' = IF t >= 3 THEN "again" ELSE "blocked"
  /\ stamp' = 3 /\ UNCHANGED <<mode,t,expired,gone,late>>
blocked ==
  /\ pc = "blocked" /\ t >= stamp /\ pc' = "again"
  /\ UNCHANGED <<mode,t,stamp,expired,gone,late>>

\* One reading of the ProcessClock is the start of the caller's wait and of
\* the deadline that goes with the call.
send ==
  /\ pc = "send" /\ t = 0
  /\ stamp' \in (IF TRUE \* one clock fence
                 THEN {t+2} ELSE {t+2,t+3})
  /\ pc' = "port" /\ UNCHANGED <<mode,t,expired,gone,late>>
giveUp ==
  /\ mode = "call" /\ pc # "send" /\ t >= 2 /\ ~gone /\ gone' = TRUE
  /\ UNCHANGED <<mode,t,pc,stamp,expired,late>>
serve ==
  /\ pc = "port"
  /\ LET dropped == t >= stamp \* deadline fence
     IN pc' = (IF dropped THEN "dropped" ELSE "served") /\ late' = (gone /\ ~dropped)
  /\ UNCHANGED <<mode,t,stamp,expired,gone>>
Next == Tick \/ read \/ spendAfterSweep \/ refused \/ block \/ blocked
        \/ send \/ giveUp \/ serve
AtUse == ~expired
Retry == pc = "again" => t >= 3
OneDeadline == ~late
=============================================================================
