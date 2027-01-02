------------------------------ MODULE Overlap ------------------------------
\* Jobs with one WithoutOverlapping key: the lock each try takes, the handler
\* under it, and what becomes of a job that finds it taken. README.md tells how to
\* read it.
EXTENDS Integers, FiniteSets
CONSTANTS J,        \* jobs of the key
          Workers,
          Tries,    \* how often a job may be reserved
          Drops,    \* of {TRUE,FALSE}: dontRelease
          Kinds,    \* what may go wrong (README.md)
          Mishaps   \* and how often in all
VARIABLE s

Can(t, kind) == kind \in Kinds /\ t.mishaps > 0
Mishap(t) == [t EXCEPT !.mishaps = @ - 1]
Wrong(t, what) == [t EXCEPT !.wrong = @ \cup {what}]

Init ==
    \E d \in Drops :
      s = [drops |-> d, own |-> 0,
           job |-> [j \in J |-> "wait"], tries |-> [j \in J |-> 0],
           by |-> [j \in J |-> 0], \* a try has a number, 10j + its count: the owner of its lock
           does |-> [w \in Workers |-> "idle"], has |-> [w \in Workers |-> 0],
           run |-> [w \in Workers |-> 0],
           beside |-> {}, lost |-> {}, causes |-> {},
           mishaps |-> Mishaps, wrong |-> {}]

Idle(t, w) == [t EXCEPT !.does[w] = "idle", !.has[w] = 0, !.run[w] = 0]
Holds(t, w) == t.has[w] # 0 /\ t.job[t.has[w]] = "held" /\ t.by[t.has[w]] = w
\* What the queue is told of the job of w, if it is w's still.
Tell(t, w, what) == IF Holds(t, w)
                    THEN [t EXCEPT !.job[t.has[w]] = what, !.by[t.has[w]] = 0]
                    ELSE t
\* A try after the last one fails without running.
Reserve(w, j) ==
    /\ s.does[w] = "idle" /\ s.job[j] = "wait"
    /\ s' = IF s.tries[j] = Tries THEN [s EXCEPT !.job[j] = "failed"]
            ELSE [s EXCEPT !.job[j] = "held", !.by[j] = w, !.tries[j] = @ + 1,
                           !.has[w] = j, !.does[w] = "take",
                           !.run[w] = 10 * j + s.tries[j]]

\* The handler of the run r begins: those at work have lost their lock, or it is
\* wrong.
AtWork(t) == {t.run[w] : w \in {v \in Workers : t.does[v] \in {"work","left"}}}
             \cup t.beside
Begin(t, w) ==
    LET u == [t EXCEPT !.does[w] = "work", !.own = t.run[w]]
    IN IF AtWork(t) \subseteq {l[1] : l \in t.lost}
       THEN [u EXCEPT !.causes = @ \cup {l[2] : l \in {m \in t.lost : m[1] \in AtWork(t)}}]
       ELSE Wrong(u, "beside")

\* WithoutOverlapping.handle. When the store fails, the lock it may have taken is
\* given back (or ends with its time), and the job waits for another try.
Take(w) ==
    /\ s.does[w] = "take"
    /\ \/ s.own = 0 /\ s' = Begin(s, w)
       \/ s.own # 0 /\ s' = Idle(Tell(s, w, IF s.drops THEN "dropped" ELSE "wait"), w)
       \/ /\ Can(s, "fail")
          /\ \E isLeft \in BOOLEAN :
               s' = Idle(Tell([Mishap(s) EXCEPT !.own = IF isLeft /\ @ = 0
                                                        THEN s.run[w] ELSE @],
                              w, "wait"), w)
Release(t, w) == IF t.own = t.run[w] THEN [t EXCEPT !.own = 0]
                 ELSE t
\* The handler ends, done or to be tried again: the lock goes first. A lock that is
\* not given back ends with its time.
Ends(w) ==
    /\ s.does[w] = "work"
    /\ s' = [Release(s, w) EXCEPT !.does[w] = "told"]
       \/ (Can(s, "fail") /\ s' = [Mishap(s) EXCEPT !.does[w] = "told"])
Told(w) == /\ s.does[w] = "told"
           /\ \E what \in {"done","wait"} : s' = Idle(Tell(s, w, what), w)
\* A handler past its timeout goes on, and keeps the lock until its time ends.
TimedOut(w) ==
    /\ s.does[w] = "work" /\ Can(s, "late")
    /\ s' = [Idle(Tell(Mishap(s), w, "wait"), w) EXCEPT !.beside = @ \cup {s.run[w]}]
LeftEnds == \E r \in s.beside : s' = [s EXCEPT !.beside = @ \ {r}]
\* A worker dies with its handler, and its job waits again after retry_after.
Dies(w) == /\ s.does[w] \notin {"idle","dead"} /\ Can(s, "die")
           /\ s' = [Mishap(s) EXCEPT !.does[w] = "dead"]
\* It does so too when the worker stands still for that long.
Reclaim(j) ==
    /\ s.job[j] = "held"
    /\ \/ s.does[s.by[j]] = "dead" /\ s' = [s EXCEPT !.job[j] = "wait", !.by[j] = 0]
       \/ Can(s, "stand") /\ s' = [Mishap(s) EXCEPT !.job[j] = "wait", !.by[j] = 0]
\* The lock's time (expiresAfter) ends: always when nobody gives it back, and
\* before its handler has ended when that takes longer.
Expires ==
    /\ s.own # 0
    /\ \/ s.own \notin AtWork(s) /\ s' = [s EXCEPT !.own = 0]
       \/ /\ s.own \in AtWork(s) /\ "time" \in Kinds
          /\ s' = [s EXCEPT !.own = 0, !.lost = @ \cup {<<s.own, "time">>}]

Next == \/ \E w \in Workers : \/ Take(w) \/ Ends(w) \/ Told(w) \/ TimedOut(w)
                              \/ Dies(w) \/ \E j \in J : Reserve(w, j)
        \/ \E j \in J : Reclaim(j)
        \/ LeftEnds \/ Expires
Spec == Init /\ [][Next]_s
\* Not that a handler ends, but its lock does.
Fair == /\ \A w \in Workers : /\ WF_s(Take(w)) /\ WF_s(Ends(w)) /\ WF_s(Told(w))
        /\ \A j \in J : WF_s(s.job[j] = "held" /\ s.does[s.by[j]] = "dead" /\ Reclaim(j))
        /\ \A j \in J : SF_s(\E w \in Workers : Reserve(w, j))
        /\ WF_s(Expires)
LiveSpec == Spec /\ Fair

----------------------------------------------------------------------------
\* What holds.

\* Two never work at the same time while their locks last.
Alone == "beside" \notin s.wrong
\* A handler at work has the lock, until its time is over.
Locked == \A r \in AtWork(s) : s.own = r \/ \E l \in s.lost : l[1] = r
\* A job that had to wait is on the queue, or somebody has it, or it has ended: done,
\* failed after its tries, or dropped because dontRelease says so.
NotLost == \A j \in J : /\ s.job[j] = "held" => s.does[s.by[j]] # "idle" /\ s.has[s.by[j]] = j
                        /\ s.job[j] = "dropped" => s.drops
\* While a worker is free it does not wait for ever, whatever became of the one
\* before it; and each lock ends.
Moves == \A j \in J : s.job[j] = "wait" ~>
                      s.job[j] # "wait" \/ \A w \in Workers : s.does[w] # "idle"
Frees == s.own # 0 ~> s.own = 0

\* What is to be reached all the same (witnesses.sh): two at work since the lock of
\* one ran out; a job that failed because each try found the lock taken; and one that
\* went on after another gave the lock back.
NotTime == "time" \notin s.causes
NotFailed == ~(\E j \in J : s.job[j] = "failed" /\ s.mishaps = Mishaps)
NotAfter == ~(\A j \in J : s.job[j] = "done" /\ \E k \in J : s.tries[k] = 2)
====
