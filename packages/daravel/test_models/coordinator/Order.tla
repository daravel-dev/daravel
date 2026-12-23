------------------------------- MODULE Order -------------------------------
(* Two calls of one worker, on the port in the order in which they were sent,
   and the order in which the coordinator does them. The queues have room. *)
EXTENDS Sequences, Naturals
VARIABLES gaveUp, p, state, n, normal, bulk, ran
C == "critical"
N == "normal"
B == "bulk"
Health == {"healthy","lagging","saturated"}
Init ==
  /\ gaveUp = FALSE /\ p \in [1..2 -> {C,N,B}] /\ state \in Health /\ n = 1
  /\ normal = <<>> /\ bulk = <<>> /\ ran = <<>>
assess ==
  /\ state' \in Health /\ UNCHANGED <<gaveUp,p,n,normal,bulk,ran>>
\* Coordinator._expiredNow, for a call put off whose caller gave up.
Kept(q) == IF gaveUp /\ q # <<>> /\ Head(q) = 1
           THEN Tail(q) \* deadline fence
           ELSE q
route ==
  LET nb == normal # <<>> \* normal fence
      bb == bulk # <<>> \* bulk fence
      refuse == p[n] = B /\ state = "saturated"
      dn == p[n] = N /\ (state = "saturated" \/ nb)
      db == p[n] = B /\ ~refuse /\ (state = "lagging" \/ bb)
  IN /\ n <= 2
     /\ n' = n+1 /\ UNCHANGED <<gaveUp,p,state>>
     /\ normal' = IF dn THEN Append(normal,n) ELSE normal
     /\ bulk' = IF db THEN Append(bulk,n) ELSE bulk
     /\ ran' = IF refuse \/ dn \/ db THEN ran ELSE Append(ran,n)
\* One turn takes both. A bulk call has one place in sixteen, so it can come
\* before a normal one that waits behind others.
drain ==
  LET b == IF state = "saturated" THEN <<>> ELSE bulk
  IN /\ normal # <<>> \/ bulk # <<>>
     /\ ran' \in {ran \o Kept(normal) \o b, ran \o b \o Kept(normal)}
     /\ normal' = <<>> /\ bulk' = <<>>
     /\ UNCHANGED <<gaveUp,p,n,state>>
\* The caller of call 1 stops waiting; what it does next is call 2.
giveUp ==
  /\ n = 2 /\ normal = <<1>> /\ ~gaveUp /\ gaveUp' = TRUE
  /\ UNCHANGED <<p,state,n,normal,bulk,ran>>
Next == assess \/ route \/ drain \/ giveUp
Reverse == ran = <<2,1>>
CriticalFIFO == p = <<C,C>> => ~Reverse
NormalFIFO == p = <<N,N>> => ~Reverse
BulkFIFO == p = <<B,B>> => ~Reverse
ReversalClasses == Reverse => p \in {<<N,C>>,<<B,C>>,<<B,N>>,<<N,B>>}
\* A caller that waits for each call before the next one sees no reversal,
\* also when the wait ended with a timeout (the write, then the unlock).
LateWrite == gaveUp => ~Reverse
NormalCritical == p = <<N,C>> => ~Reverse
NormalBulk == p = <<N,B>> => ~Reverse
BulkCritical == p = <<B,C>> => ~Reverse
BulkNormal == p = <<B,N>> => ~Reverse

\* flushLocks, then a lock call. The bit: A holds a live lock. 2: no result.
FlushClass == C \* flush fence
Effect(op,held) ==
  CASE op = "acquire" -> <<TRUE,~held>>
    [] op = "refresh" -> <<held,held>>
    [] op = "owner" -> <<held,held>>
    [] op = "release" -> <<FALSE,held>>
    [] op = "force" -> <<FALSE,2>>
Commutes(op) == \A held \in BOOLEAN :
    <<FALSE,Effect(op,held)[2]>> = Effect(op,FALSE)
FlushFirst == (p = <<FlushClass,C>> /\ Reverse) =>
              \A op \in {"acquire","refresh","owner","release","force"} : Commutes(op)
=============================================================================
