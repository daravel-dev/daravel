--------------------------- MODULE Schedule ---------------------------
EXTENDS Integers
VARIABLES time, at, local, pc, stopped, minute, owner, until, ran, wrong
vars == <<time,at,local,pc,stopped,minute,owner,until,ran,wrong>>
Servers == {1,2}
Lease == <<owner,until>>
Clock == <<time,at,local>>
\* Each database client can use its host clock. Alternatively the two
\* schedulers differ at entry but compare expirations on a common clock.
Now(i) == IF local THEN time+2*(i-1) ELSE time
Key(i) == at[i] \div 60
State(i,p) == pc' = [pc EXCEPT ![i] = p]
Init ==
    /\ time = 0 /\ local \in BOOLEAN
    \* Scheduler.run captures UTC at entry. The second clock is two
    \* seconds ahead, sometimes across a minute boundary.
    /\ \E first \in {55,59} : at = [i \in Servers |-> first+2*(i-1)]
    /\ pc = [i \in Servers |-> "filter"] /\ stopped = {}
    /\ minute = [k \in 0..1 |-> 0]
    \* An earlier task may have died holding the overlap lock.
    /\ owner \in {0,3} /\ until = IF owner = 3 THEN 2 ELSE 0
    /\ ran = {} /\ wrong = FALSE

\* Scheduler._begin after filters, claim onOneServer first.
Claim(i) ==
    /\ pc[i] = "filter"
    /\ IF minute[Key(i)] = 0
       THEN /\ minute' = [minute EXCEPT ![Key(i)] = i] /\ State(i,"claim")
       ELSE /\ UNCHANGED minute /\ State(i,"other")
    /\ UNCHANGED <<Clock,stopped,Lease,ran,wrong>>

\* Scheduler.stop while waiting for the reply to either acquire.
Stop(i) ==
    /\ pc[i] \in {"claim","taken","busy"} /\ i \notin stopped
    /\ stopped' = stopped \cup {i}
    /\ UNCHANGED <<Clock,pc,minute,Lease,ran,wrong>>

\* Scheduler._begin -> Lock.acquire, two-second TTL.
Overlap(i) ==
    /\ pc[i] = "claim"
    /\ IF owner = 0 \/ Now(i) >= until
       THEN /\ owner' = i /\ until' = Now(i)+2 /\ State(i,"taken")
       ELSE /\ UNCHANGED Lease /\ State(i,"busy")
    /\ wrong' = (owner' = i /\ owner # 0 /\ Now(i) < until)
    /\ UNCHANGED <<Clock,stopped,minute,ran>>

\* Scheduler._begin after the overlap lock was refused: whoever starts nothing
\* gives the minute back, stopped or not.
Refused(i) ==
    /\ pc[i] = "busy"
    /\ State(i,"return")
    /\ UNCHANGED <<Clock,stopped,minute,Lease,ran,wrong>>

\* Scheduler._begin after taking both locks, starts _execute or gives
\* back the locks. A stop during execution does not return the minute.
Start(i) ==
    /\ pc[i] = "taken"
    /\ IF i \in stopped THEN State(i,"cancel") /\ UNCHANGED ran
       ELSE State(i,"running") /\ ran' = ran \cup {i}
    /\ UNCHANGED <<Clock,stopped,minute,Lease,wrong>>

\* Scheduler._releaseLogged or _execute finally -> Lock.release.
Release(i) ==
    /\ pc[i] \in {"running","cancel"}
    /\ State(i,IF pc[i] = "cancel" THEN "return" ELSE "done")
    /\ IF owner = i
       THEN /\ owner' = 0 /\ until' = 0 /\ wrong' = (owner # i)
       ELSE UNCHANGED <<Lease,wrong>>
    /\ UNCHANGED <<Clock,stopped,minute,ran>>

\* Scheduler._releaseLogged for this run's newly claimed minute.
GiveBack(i) ==
    /\ pc[i] = "return"
    /\ State(i,"skipped")
    /\ minute' = [minute EXCEPT ![Key(i)] = IF @ = i THEN 0 ELSE @]
    /\ UNCHANGED <<Clock,stopped,Lease,ran,wrong>>

\* Process death leaves committed locks to expire in the store.
Active(i) == pc[i] \in {"filter","claim","taken","busy","cancel","return","running"}
Die(i) ==
    /\ Active(i) /\ State(i,"dead")
    /\ UNCHANGED <<Clock,stopped,minute,Lease,ran,wrong>>

\* Passage of store time. After the last acquire, advance past all
\* TTLs, including the 23 hours of the minute lock. Expired means acquirable.
Tick ==
    /\ IF time < 3 THEN time' = time+1
       ELSE /\ time = 3 /\ \A i \in Servers : pc[i] \notin {"filter","claim"}
            /\ time' = 82806
    /\ UNCHANGED <<at,local,pc,stopped,minute,Lease,ran,wrong>>

Work(i) == Claim(i) \/ Overlap(i) \/ Refused(i) \/ Start(i) \/ Release(i) \/ GiveBack(i)
Next == Tick \/ \E i \in Servers : Work(i) \/ Stop(i) \/ Die(i)
Spec == Init /\ [][Next]_vars

Returned == \A i \in Servers : pc[i] = "skipped" => minute[Key(i)] # i
OneServer == \A i \in ran : minute[Key(i)] = i
NoStoppedStart == ran \cap stopped = {}
OwnerOnly == ~wrong
LiveSpec == Spec /\ WF_vars(Tick) /\ (\A i \in Servers : WF_vars(Work(i)))
Settles == <>(\A i \in Servers : ~Active(i))
AvailableAgain == <>(time >= 82806 /\ time >= until)
=======================================================================
