------------------------------ MODULE Unique ------------------------------
\* Dispatches of one unique id (Job.uniqueId), the lock each takes, its job on
\* the queue, and the workers that end it (QueueManager, JobProcessor). README.md
\* tells how to read it.
EXTENDS Integers, FiniteSets
CONSTANTS N,        \* dispatches; they come in the order of their numbers
          Workers,
          Stores,   \* {"one"}: queue and locks in one database; {"two"}: apart
          Opens,    \* of {TRUE,FALSE}: may a dispatch be in a transaction
          Kinds,    \* what may go wrong (README.md)
          Mishaps   \* and how often in all
VARIABLE s
D == 1..N

----------------------------------------------------------------------------
Can(t, kind) == kind \in Kinds /\ t.mishaps > 0
Mishap(t) == [t EXCEPT !.mishaps = @ - 1]
Wrong(t, what) == [t EXCEPT !.wrong = @ \cup {what}]
Queued(t, d) == t.job[d] \in {"wait","held"}
\* Why the job of d has no lock any more, or its lock no job: the first reason.
Excuse(t, d, why) == IF t.why[d] = "" THEN [t EXCEPT !.why[d] = why] ELSE t

\* Lock.release of the dispatch d: the lock of its own owner alone.
Release(t, d) ==
    LET u == [t EXCEPT !.left[d] = FALSE]
    IN IF t.own # 0 /\ t.owner[t.own] = t.owner[d] THEN [u EXCEPT !.own = 0]
       ELSE u
\* A release that failed is tried again later (_unreleased).
Unreleased(t, d) == [Mishap(t) EXCEPT !.left[d] = TRUE]

\* The lock is taken by d. A job of another dispatch that is queued must have lost
\* its own.
Taken(t, d) ==
    LET u == [t EXCEPT !.own = d]
        others == {q \in D \ {d} : \/ Queued(t, q) /\ t.named[q]
                                  \/ t.at[q] \in {"open","push"}}
    IN IF \E q \in others : t.why[q] = "" THEN Wrong(u, "two")
       ELSE u

----------------------------------------------------------------------------
\* The dispatch.

Init ==
    \E st \in Stores, o \in [D -> Opens] :
      s = [store |-> st, open |-> o, own |-> 0, owner |-> [d \in D |-> d],
           at |-> [d \in D |-> "away"], job |-> [d \in D |-> "none"],
           by |-> [d \in D |-> 0], named |-> [d \in D |-> TRUE],
           left |-> [d \in D |-> FALSE], why |-> [d \in D |-> ""],
           does |-> [w \in Workers |-> "idle"], has |-> [w \in Workers |-> 0],
           fails |-> [w \in Workers |-> FALSE],
           mishaps |-> Mishaps, wrong |-> {}]

\* QueueManager._acquireUnique. One whose answer is lost is given back, or is left
\* for later. The next dispatch of the same process does that first (_giveBackFirst).
Take(d) ==
    /\ s.at[d] = "away" /\ (d > 1 => s.at[d-1] # "away")
    /\ \/ s.own = 0 /\ s' = [Taken(s, d) EXCEPT !.at[d] =
                                IF s.open[d] THEN "open" ELSE "push"]
       \/ s.own # 0 /\ s' = [s EXCEPT !.at[d] = "skipped"]
       \/ /\ s.own # 0 /\ s.left[s.own] /\ s.at[s.own] = "threw"
          /\ s' = [Taken(s, d) EXCEPT !.left[s.own] = FALSE, !.owner[d] = d,
                                   !.at[d] = IF s.open[d] THEN "open" ELSE "push"]
       \/ /\ Can(s, "fail")
          /\ LET t == [IF s.own = 0 THEN Taken(s, d) ELSE s EXCEPT !.at[d] = "threw"]
             IN s' = Mishap(Release(t, d)) \/ s' = Unreleased(t, d)

\* The transaction around it ends; a rollback gives the lock back.
Commits(d) == s.at[d] = "open" /\ s' = [s EXCEPT !.at[d] = "push"]
RollsBack(d) ==
    /\ s.at[d] = "open"
    /\ LET t == [s EXCEPT !.at[d] = "threw"]
       IN s' = Release(t, d) \/ (Can(s, "fail") /\ s' = Unreleased(t, d))

\* QueueManager._pushHeld: a push that fails gives the lock back, also when the job
\* is on the queue all the same.
Push(d) ==
    /\ s.at[d] = "push"
    /\ \/ s' = [s EXCEPT !.at[d] = "queued", !.job[d] = "wait"]
       \/ /\ Can(s, "fail")
          /\ \E isThere \in BOOLEAN :
               LET t == [s EXCEPT !.at[d] = "threw",
                                  !.job[d] = IF isThere THEN "wait" ELSE @]
                   u == IF isThere THEN Excuse(t, d, "unheard") ELSE t
               IN s' = Mishap(Release(u, d)) \/ s' = Unreleased(u, d)

\* The process of the dispatch dies: its lock is left to its time (uniqueFor).
DispatchDies(d) ==
    /\ s.at[d] \in {"open","push"} /\ Can(s, "die")
    /\ s' = Excuse([Mishap(s) EXCEPT !.at[d] = "died"], d, "died")

----------------------------------------------------------------------------
\* The workers.

Go(t, w, where) == [t EXCEPT !.does[w] = where]
Idle(t, w) == [t EXCEPT !.does[w] = "idle", !.has[w] = 0, !.fails[w] = FALSE]
\* The job is its still, also when its reservation has ended (retry_after) and nobody
\* has taken the job since.
Owns(t, w) == Queued(t, t.has[w]) /\ t.by[t.has[w]] = w

Reserve(w, d) ==
    /\ s.does[w] = "idle" /\ s.job[d] = "wait"
    /\ LET t == [s EXCEPT !.job[d] = "held", !.by[d] = w,
                          !.has[w] = d, !.does[w] = "work"]
           v == s.by[d] \* who had it before, and may be about to release its lock
       IN s' = IF v # 0 /\ s.has[v] = d /\ s.does[v] = "free"
                THEN Excuse(t, d, "between") ELSE t
\* It is released to be tried again, and keeps its lock.
Again(w) ==
    /\ s.does[w] = "work"
    /\ LET d == s.has[w]
           t == IF Owns(s, w) THEN [s EXCEPT !.job[d] = "wait", !.by[d] = 0] ELSE s
       IN s' = Idle(IF s.job[d] = "gone" /\ s.named[d] THEN Release(t, d) ELSE t, w)
\* It is done, or fails for good. JobProcessor._finish: in one transaction where
\* the queue and the locks are in one database ...
Removed(t, w) ==
    LET u == IF Queued(t, t.has[w]) /\ ~Owns(t, w) THEN Wrong(t, "removed") ELSE t
    IN [u EXCEPT !.job[t.has[w]] = IF t.fails[w] THEN "failed" ELSE "gone",
                 !.by[t.has[w]] = 0]
Done(w) ==
    /\ s.does[w] = "work"
    /\ \E f \in BOOLEAN :
         LET t == [s EXCEPT !.fails[w] = f]
         IN s' = IF s.store = "two" /\ s.named[s.has[w]] THEN Go(t, w, "ask")
                 ELSE IF ~Owns(t, w)
                 THEN Idle(IF t.job[t.has[w]] = "gone" /\ t.named[t.has[w]]
                           THEN Release(t, t.has[w]) ELSE t, w)
                 ELSE Idle(Removed(IF s.named[s.has[w]] THEN Release(t, s.has[w])
                                   ELSE t, w), w)
\* ... else whether it is still this worker's, the lock, and the job.
Ask(w) ==
    /\ s.does[w] = "ask"
    /\ s' = IF Queued(s, s.has[w]) /\ ~Owns(s, w) THEN Idle(s, w) ELSE Go(s, w, "free")
Free(w) ==
    /\ s.does[w] = "free"
    /\ LET d == s.has[w]
           t == Go(s, w, "remove")
           u == IF Owns(s, w) THEN Excuse(t, d, "between") ELSE t
       IN \/ s' = Release(u, d)
          \/ Can(s, "fail") /\ s' = Unreleased(u, d)
Remove(w) ==
    /\ s.does[w] = "remove"
    /\ s' = Idle(IF Owns(s, w) THEN Removed(s, w) ELSE s, w)

\* A worker dies, or stands still for longer than retry_after: its job waits again.
WorkerDies(w) ==
    /\ s.does[w] \notin {"idle","dead"} /\ Can(s, "die")
    /\ LET t == [Mishap(s) EXCEPT !.does[w] = "dead"]
       IN s' = IF s.job[s.has[w]] = "gone" THEN Excuse(t, s.has[w], "killed") ELSE t
Reclaim(d) ==
    /\ s.job[d] = "held"
    /\ LET t == [s EXCEPT !.job[d] = "wait"]
           u == IF s.does[s.by[d]] = "free" THEN Excuse(t, d, "between") ELSE t
       IN \/ s.does[s.by[d]] = "dead" /\ s' = t
          \/ Can(s, "stand") /\ s' = Mishap(u)

----------------------------------------------------------------------------
\* The rest.

\* The unique lock runs out (uniqueFor) before its job is done.
Ttl == /\ s.own # 0 /\ Can(s, "time")
       /\ s' = Excuse([Mishap(s) EXCEPT !.own = 0], s.own, "time")
\* The end of a lock that nobody gives back.
End == /\ s.own # 0 /\ s.why[s.own] \in {"died","killed"}
       /\ s' = [s EXCEPT !.own = 0]
LeftAgain(d) == s.left[d] /\ s' = Release(s, d)
\* queue:clear: a job that waits goes, and its lock is given back.
Clear(d) ==
    /\ s.job[d] = "wait" /\ "clear" \in Kinds
    /\ LET t == [s EXCEPT !.job[d] = "gone"]
       IN \/ s' = IF s.named[d] THEN Release(t, d) ELSE t
          \/ Can(s, "fail") /\ s.named[d] /\ s' = Unreleased(t, d)
          \/ Can(s, "die") /\ s.named[d] /\ s' = Excuse(Mishap(t), d, "died")
\* and one that a worker has goes too; its lock is the worker's to give back, and
\* nobody's when that has died.
ClearHeld(d) == /\ s.job[d] = "held" /\ "clear" \in Kinds
                /\ LET t == [s EXCEPT !.job[d] = "gone", !.by[d] = 0]
                   IN s' = IF s.does[s.by[d]] = "dead" THEN Excuse(t, d, "killed")
                           ELSE t
\* queue:retry: it runs again and names no lock.
RetryFailed(d) == /\ s.job[d] = "failed" /\ Can(s, "retry")
                  /\ s' = [Mishap(s) EXCEPT !.job[d] = "wait", !.named[d] = FALSE]

Next ==
    \/ \E d \in D : \/ Take(d) \/ Commits(d) \/ RollsBack(d) \/ Push(d)
                    \/ DispatchDies(d) \/ Reclaim(d) \/ LeftAgain(d) \/ Clear(d)
                    \/ ClearHeld(d) \/ RetryFailed(d)
                    \/ \E w \in Workers : Reserve(w, d)
    \/ \E w \in Workers : \/ Again(w) \/ Done(w) \/ Ask(w) \/ Free(w)
                          \/ Remove(w) \/ WorkerDies(w)
    \/ Ttl \/ End
Spec == Init /\ [][Next]_s

----------------------------------------------------------------------------
\* What holds.

\* While the lock lasts no second job of the id is queued.
Single == "two" \notin s.wrong
\* A job that is queued has its lock.
Locked == \A d \in D : Queued(s, d) /\ s.named[d] /\ s.why[d] = "" => s.own = d
\* A lock whose job has ended in any way, or was never queued, is given back: at
\* once, or when the store that refused it is asked again.
NoneLeft ==
    s.own # 0 => LET d == s.own IN
      \/ Queued(s, d) \/ s.at[d] \in {"open","push"}
      \/ s.left[d] \/ s.why[d] \in {"died","killed"}
      \/ \E w \in Workers : s.has[w] = d /\ s.does[w] # "dead"
\* A worker does not end a job that waits again or that another has by now.
OneHolder == /\ "removed" \notin s.wrong
             /\ \A d \in D : s.job[d] = "held" => s.does[s.by[d]] # "idle"

\* What is to be reached all the same (witnesses.sh). A second job is queued beside
\* one that has no lock any more, since
Beside(why) == \E d \in D : /\ Queued(s, d) /\ s.why[d] = why
                            /\ \E q \in D \ {d} : Queued(s, q) /\ s.named[q]
NotTime == ~Beside("time")        \* uniqueFor was over,
NotUnheard == ~Beside("unheard")  \* the answer to the push was lost,
NotBetween == ~Beside("between")  \* the lock was given back and the job not yet removed.
\* A lock is left behind until its time ends, since the process that had dispatched
\* the job, or cleared it, died; or the worker of a job that was cleared.
NotDied == ~(s.own # 0 /\ s.why[s.own] = "died")
NotKilled == ~(s.own # 0 /\ s.why[s.own] = "killed")
====
