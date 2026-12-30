------------------------------- MODULE Quota -------------------------------
(* One rate-limited key, its counter in the coordinator (MemoryRateLimitStore)
   and two workers that lease hits of it (ProcessRateLimitStore). A window
   lasts 3 ticks, leaseTtl is 2, the caller waits 1. "fence" marks the guards
   that mutants.sh takes out. *)
EXTENDS Naturals
CONSTANT CanClear
VARIABLES t, reset, hits, gen, cleared, w, old, admitted, spent, wrong, batch
vars == <<t,reset,hits,gen,cleared,w,old,admitted,spent,wrong,batch>>
N == 3
Workers == 1..2
Idle == [phase |-> "idle", n |-> 0, due |-> 0, endAt |-> 0, gen |-> 0]
Min(a,b) == IF a < b THEN a ELSE b
Init ==
  /\ t = 0 /\ reset = 0 /\ hits = 0 /\ gen = 0 /\ cleared = FALSE
  /\ batch \in [Workers -> 1..2]
  /\ w = [i \in Workers |-> Idle] /\ old = Idle
  /\ admitted = 0 /\ spent = 0 /\ wrong = {}

\* MemoryRateLimitStore.acquireSync, and _bucket for a window that starts.
\* A refusal is left out: it grants nothing.
acquireSync(i) ==
  LET fresh == t >= reset
      base == IF fresh THEN 0 ELSE hits
      grant == Min(N-base, batch[i])
      g == IF fresh THEN gen+1 ELSE gen
  IN /\ w[i] = Idle /\ base < N
     /\ reset' = IF fresh THEN t+3 ELSE reset
     /\ hits' = base+grant /\ gen' = g
     /\ w' = [w EXCEPT ![i] = [phase |-> "reply", n |-> grant, due |-> t+1,
                               endAt |-> reset', gen |-> g]]
     /\ admitted' = IF fresh THEN 0 ELSE admitted
     /\ spent' = IF fresh THEN 0 ELSE spent
     /\ UNCHANGED <<t,cleared,old,wrong,batch>>

\* One hit is spent: the first as the answer comes (_acquire), the others from
\* the lease (_leased).
spend(i) ==
  LET a == w[i]
      first == a.phase = "reply"
      why == (IF t >= a.endAt THEN {IF first THEN "answer" ELSE "held"} ELSE {})
             \cup (IF ~first /\ t >= a.due THEN {"ttl"} ELSE {})
             \cup (IF t < a.endAt /\ (reset = 0 \/ a.gen # gen)
                   THEN {"cleared"} ELSE {})
  IN /\ \/ first /\ t <= a.due
           /\ t < a.endAt \* answer fence
        \/ a.phase = "held"
           /\ t < a.due \* lease fence
     /\ w' = [w EXCEPT ![i] = IF a.n = 1 THEN Idle ELSE
                [a EXCEPT !.phase = "held", !.n = @-1,
                          !.due = IF first
                            THEN Min(t+2, a.endAt) \* window fence
                            ELSE @]]
     /\ batch' = IF a.n = 1 THEN [batch EXCEPT ![i] = 2] ELSE batch
     /\ admitted' = IF t < reset THEN admitted+1 ELSE admitted
     /\ spent' = IF reset # 0 /\ a.gen = gen THEN spent+1 ELSE spent
     /\ wrong' = wrong \cup why
     /\ UNCHANGED <<t,reset,hits,gen,cleared,old>>

\* An answer that comes after the end of its window: asked for again.
discard(i) ==
  /\ w[i].phase = "reply" /\ t >= w[i].endAt
  /\ w' = [w EXCEPT ![i] = Idle]
  /\ UNCHANGED <<t,reset,hits,gen,cleared,old,admitted,spent,wrong,batch>>

\* The caller gave up on the answer, or the lease ran out (_sweep, _retire).
retire(i) ==
  /\ w[i].phase \in {"held","reply"} /\ t >= w[i].due
  /\ batch' = IF w[i].phase = "held" THEN [batch EXCEPT ![i] = 1] ELSE batch
  /\ w' = [w EXCEPT ![i].phase = "return"]
  /\ UNCHANGED <<t,reset,hits,gen,cleared,old,admitted,spent,wrong>>

\* MemoryRateLimitStore._giveBack
GiveBack(a) ==
  LET match == a.gen = gen \* generation fence
  IN /\ hits' = IF match /\ reset # 0 THEN
                   IF hits > a.n THEN hits-a.n ELSE 0
                ELSE hits
     /\ wrong' = IF hits' # hits /\ a.gen # gen
                 THEN wrong \cup {"refund"} ELSE wrong
     /\ UNCHANGED <<t,reset,gen,cleared,admitted,spent,batch>>
giveBack(i) ==
  /\ w[i].phase = "return" /\ w' = [w EXCEPT ![i] = Idle]
  /\ GiveBack(w[i]) /\ UNCHANGED old
giveBackOld == old # Idle /\ old' = Idle /\ GiveBack(old) /\ UNCHANGED w

\* Worker 2 clears the key: it gives its lease back, and an answer on its way
\* when it comes. Meanwhile it asks anew.
clear ==
  /\ CanClear /\ ~cleared /\ reset # 0
  /\ w[2].phase \in {"idle","held","reply"}
  /\ cleared' = TRUE /\ reset' = 0 /\ hits' = 0 /\ spent' = 0 /\ admitted' = 0
  /\ batch' = [batch EXCEPT ![2] = 1]
  /\ LET flight == w[2].phase \in {"held","reply"} \* flight fence
     IN old' = IF flight THEN w[2] ELSE Idle
  /\ w' = IF old' = Idle /\ w[2].phase = "reply" THEN w
          ELSE [w EXCEPT ![2] = Idle]
  /\ UNCHANGED <<t,gen,wrong>>
Tick ==
  /\ t < (IF CanClear THEN 3 ELSE 6) /\ t' = t+1
  /\ UNCHANGED <<reset,hits,gen,cleared,w,old,admitted,spent,wrong,batch>>
Next == Tick \/ clear \/ giveBackOld
        \/ (\E i \in Workers : acquireSync(i) \/ spend(i) \/ discard(i)
                               \/ retire(i) \/ giveBack(i))

Out(a) == IF reset # 0 /\ a.gen = gen /\ a # Idle THEN a.n ELSE 0
\* A discarded answer's hits stay counted: its window is over.
Book == t < reset => hits = spent + Out(w[1]) + Out(w[2]) + Out(old) /\ hits <= N
\* The limit holds across the end of a window.
WindowCap == ~cleared => admitted <= N
Answer == "answer" \notin wrong
Held == "held" \notin wrong
LocalTTL == "ttl" \notin wrong
OwnRefund == "refund" \notin wrong
\* What the worker that cleared the key had leased is not spent any more...
OwnClear == cleared => ~(w[2].phase \in {"reply","held"} /\ w[2].n > 0
                         /\ (reset = 0 \/ w[2].gen # gen) /\ t < w[2].endAt)
\* ...what the others hold is, one limit of it at most between them.
ClearBound == admitted <= spent + N /\ spent <= N
Cleared == "cleared" \notin wrong
ClearCap == admitted <= N
=============================================================================
