------------------------- MODULE Idempotent -------------------------
\* Requests with one Idempotency-Key (IdempotentMiddleware): each at a node of
\* its own, all with one store for the lock and the record. README.md tells how to
\* read it.
EXTENDS Integers, FiniteSets
CONSTANTS N,        \* requests; they come in the order of their numbers
          Bodies,   \* {1}, or {1,2}: some have another body
          Users,    \* {1}, or {1,2}: some are of another user (route, host)
          Clocks,   \* of {TRUE,FALSE}: may a node's clock be far ahead of the others
          Kinds,    \* what may go wrong (README.md)
          Mishaps   \* and how often in all
VARIABLE s
R == 1..N

----------------------------------------------------------------------------
\* What the code asks.

\* The record and the lock are of one route, host, method, user and key.
Id(t, r) == t.who[r]
Rec(t, r) == t.rec[Id(t, r)]
\* A record of an answer: [full], or [bare] when that was too large, a stream or
\* may not be kept. [bad] is damaged, and [old] is that past its time, which a
\* file does not tell. [mark] is '_ended', which takes its place and is none.
Known(t, r) == Rec(t, r).kind \in {"full","bare"}
Mine(t, r) == t.own[Id(t, r)] = r
ValuesUp(t) == t.away = "no"
LocksUp(t) == t.away # "all"
\* The lock's time does not end while its holder can extend it.
Extended(t, r) == /\ t.heart[r] = "on" /\ ~t.dead[r] /\ ~t.stood[r]
                  /\ LocksUp(t)
Up(t, r) == ~t.dead[r] /\ ~t.stood[r]

----------------------------------------------------------------------------
\* What it does. Each of these makes another state of one.

Wrong(t, what) == [t EXCEPT !.wrong = @ \cup {what}]
Can(t, kind) == kind \in Kinds /\ t.mishaps > 0
Mishap(t) == [t EXCEPT !.mishaps = @ - 1]
Go(t, r, where) == [t EXCEPT !.at[r] = where]
Say(t, r, what) == [t EXCEPT !.got[r] = IF @ = "none" THEN what ELSE @]
\* A 409 or a 503 with Retry-After, before the handler: come again.
Later(t, r, where) == Go(Say(t, r, "later"), r, where)

\* The run of q is no longer guarded, by a cause that has a name.
Lose(t, q, why) == IF q # 0 /\ t.did[q] \in {"busy","final"} /\ t.lost[q] = ""
                   THEN [t EXCEPT !.lost[q] = why] ELSE t
\* The lock k is free.
Freed(t, k, why) == Lose([t EXCEPT !.own[k] = 0], t.own[k], why)

\* IdempotentMiddleware._replay: the answer that is kept, or a 422 to another
\* body, or a last 409 when there is no answer.
Replay(t, r, where) ==
    LET k == Id(t, r)
        q == t.rec[k].by
        u == Go(t, r, where)
    IN IF t.body[q] # t.body[r] THEN Say(u, r, "other")
       ELSE LET v == Say(u, r, IF t.rec[k].kind = "full" THEN "kept" ELSE "last")
            IN IF t.who[q] # t.who[r] \/ t.body[q] # t.body[r]
               THEN Wrong(v, "of another") ELSE v

\* The handler begins. Another one of the key that has done something, or is at
\* it, must have lost what guarded it.
Begin(t, r) ==
    LET u == [t EXCEPT !.at[r] = "work", !.did[r] = "busy"]
        others == {q \in R \ {r} : /\ t.who[q] = t.who[r]
                                   /\ t.did[q] \in {"busy","final","kept"}}
    IN IF \E q \in others : t.lost[q] = "" THEN Wrong(u, "twice")
       ELSE [u EXCEPT !.causes = @ \cup {t.lost[q] : q \in others}]

\* The store takes the lock for r: one that is free, or that has run out by the
\* clock of r's node.
Taken(t, r) == LET k == Id(t, r)
               IN [Freed(t, k, "clock") EXCEPT !.own[k] = r]
Takes(t, r) == t.own[Id(t, r)] = 0 \/ t.ahead[r]
\* Lock.release: only the owner's.
Release(t, r) ==
    LET k == Id(t, r)
    IN IF t.own[k] = r THEN Freed(t, k, "")
       ELSE t
\* Cache.add and Cache.put of the record.
Adds(t, r) == Rec(t, r).kind \in {"none","old"}
Put(t, r, kind) ==
    LET u == [t EXCEPT !.rec[Id(t, r)] = [kind |-> kind, by |-> r]]
    IN IF Known(t, r) /\ Rec(t, r).by # r THEN Wrong(u, "changed") ELSE u

\* A call that got no answer in time: it was not done, or is done later.
Failed(t, r, op) ==
    {Mishap(t), [Mishap(t) EXCEPT !.air = @ \cup {[op |-> op, r |-> r]}]}

----------------------------------------------------------------------------
\* The steps of a request.

Init ==
    \E b \in [R -> Bodies], w \in [R -> Users], a \in [R -> Clocks] :
      /\ b[1] = 1 /\ w[1] = 1
      /\ s = [body |-> b, who |-> w, ahead |-> a,
              at |-> [r \in R |-> "away"], got |-> [r \in R |-> "none"],
              did |-> [r \in R |-> "no"], ans |-> [r \in R |-> "none"],
              lost |-> [r \in R |-> ""],
              heart |-> [r \in R |-> "off"],
              dead |-> [r \in R |-> FALSE], stood |-> [r \in R |-> FALSE],
              own |-> [k \in Users |-> 0],
              rec |-> [k \in Users |-> [kind |-> "none", by |-> 0]],
              away |-> "no", air |-> {}, mishaps |-> Mishaps,
              causes |-> {}, wrong |-> {}]

\* A client that broke off and comes again is the next request.
Come(r) == /\ s.at[r] = "away" /\ (r > 1 => s.at[r-1] # "away")
           /\ s' = Go(s, r, "look")

\* The first look, before there is a lock. What is damaged is looked at again
\* under the lock.
Look(r) ==
    /\ s.at[r] = "look"
    /\ \/ /\ ValuesUp(s)
          /\ s' = IF Known(s, r) THEN Replay(s, r, "end") ELSE Go(s, r, "take")
       \/ ~ValuesUp(s) /\ s' = Later(s, r, "end")
       \/ Can(s, "fail") /\ s' = Later(Mishap(s), r, "end")

\* Lock.acquire; from here on the heart extends it (_keepAlive).
Take(r) ==
    /\ s.at[r] = "take"
    /\ \/ /\ LocksUp(s)
          /\ s' = IF Takes(s, r)
                  THEN [Taken(s, r) EXCEPT !.heart[r] = "on", !.at[r] = "again"]
                  ELSE Later(s, r, "end")
       \/ ~LocksUp(s) /\ s' = Later(s, r, "end")
       \/ Can(s, "fail") /\ \E t \in Failed(s, r, "take") : s' = Later(t, r, "end")

\* The look under the lock.
Again(r) ==
    /\ s.at[r] = "again"
    /\ \/ /\ ValuesUp(s)
          /\ s' = IF Known(s, r) THEN Replay(s, r, "free")
                  ELSE IF Rec(s, r).kind \in {"bad","old"} THEN Go(s, r, "mark")
                  ELSE Go(s, r, "check")
       \/ ~ValuesUp(s) /\ s' = Later(s, r, "free")
       \/ Can(s, "fail") /\ s' = Later(Mishap(s), r, "free")

\* What is damaged: 'add' takes its place when its time is over. If it does not,
\* another may have run meanwhile.
Mark(r) ==
    /\ s.at[r] = "mark"
    /\ \/ /\ ValuesUp(s)
          /\ s' = IF Adds(s, r) THEN Go(Put(s, r, "mark"), r, "check")
                  ELSE Go(s, r, "third")
       \/ ~ValuesUp(s) /\ s' = Later(s, r, "free")
       \/ Can(s, "fail") /\ \E t \in Failed(s, r, "mark") : s' = Later(t, r, "free")
Third(r) ==
    /\ s.at[r] = "third"
    /\ \/ /\ ValuesUp(s)
          /\ s' = IF Known(s, r) THEN Replay(s, r, "free")
                  ELSE Go(Say(s, r, "last"), r, "free")
       \/ ~ValuesUp(s) /\ s' = Later(s, r, "free")

\* Lock.refresh, when it took a while: the lock may have run out. When it did not
\* take a while there is no call, and it cannot have.
Check(r) ==
    /\ s.at[r] = "check"
    /\ \/ Mine(s, r) /\ s' = Begin(s, r)
       \/ (~Mine(s, r) \/ ~LocksUp(s)) /\ s' = Later(s, r, "free")
       \/ Can(s, "fail") /\ s' = Later(Mishap(s), r, "free")

\* The request is cancelled before the handler (its timeout): it gives the key
\* back. Later it changes nothing: the handler has begun.
Cancel(r) ==
    /\ s.at[r] \in {"again","mark","third","check"} /\ Can(s, "cancel")
    /\ s' = Later(Mishap(s), r, "free")

\* The handler answers: a 4xx [no], which gives the key back, or an answer (a 5xx
\* is one) that can be kept, or cannot. The heart of one that took too long beats
\* again then, when its lock has not run out yet.
Answers(r) ==
    /\ s.at[r] = "work"
    /\ \E a \in {"no","full","bare"} :
         s' = IF a = "no"
              THEN [Go(Say(s, r, "own"), r, "free") EXCEPT !.did[r] = "refused",
                                                           !.lost[r] = ""]
              ELSE [Go(s, r, "add") EXCEPT
                      !.did[r] = "final", !.ans[r] = a,
                      !.heart[r] = IF @ = "long" /\ Mine(s, r) THEN "on" ELSE @]

\* IdempotentMiddleware._write: 'add', and when something is there a look at what.
\* The first record stays; no record, or one that has ended, is written over.
Kept(t, r) ==
    LET u == [Go(Say(t, r, "own"), r, "free") EXCEPT !.did[r] = "kept"]
        \* Another that took the lost lock may have looked before the record was there.
        hasLooked == \E q \in R \ {r} : /\ t.who[q] = t.who[r]
                                         /\ t.at[q] \in {"mark","third","check"}
    IN IF hasLooked THEN u ELSE [u EXCEPT !.lost[r] = ""]
\* A try that failed: _store, and with the answer given _storeLater, from the start.
Retry(t, r) == Go(Say(t, r, "own"), r, "add")
Add(r) ==
    /\ s.at[r] \in {"add","add2"}
    /\ \/ /\ ValuesUp(s)
          /\ s' = IF Adds(s, r) THEN Kept(Put(s, r, s.ans[r]), r)
                  ELSE Go(s, r, IF s.at[r] = "add" THEN "see" ELSE "see2")
       \/ Can(s, "fail") /\ \E t \in Failed(s, r, "add") : s' = Retry(t, r)
See(r) ==
    /\ s.at[r] \in {"see","see2"}
    /\ \/ /\ ValuesUp(s)
          /\ s' = CASE Rec(s, r).kind = "mark" -> Go(s, r, "put")
                    [] Rec(s, r).kind = "none" ->
                         Go(s, r, IF s.at[r] = "see" THEN "add2" ELSE "put")
                    [] OTHER -> Kept(s, r)
       \/ Can(s, "fail") /\ s' = Retry(Mishap(s), r)
Writes(r) ==
    /\ s.at[r] = "put"
    /\ \/ ValuesUp(s) /\ s' = Kept(Put(s, r, s.ans[r]), r)
       \/ Can(s, "fail") /\ \E t \in Failed(s, r, "put") : s' = Retry(t, r)
Writing == {"add","see","add2","see2","put"}
\* The store is away: the client gets its answer, and the tries begin anew.
NotYet(r) ==
    /\ s.at[r] \in Writing /\ ~ValuesUp(s)
    /\ s.got[r] = "none" \/ s.at[r] # "add"
    /\ s' = Retry(s, r)
\* For longer than the tries last. The lock is left to its time.
GiveUp(r) ==
    /\ s.at[r] \in Writing /\ ~ValuesUp(s) /\ s.got[r] # "none"
    /\ s' = [Lose(s, r, "gave up") EXCEPT !.at[r] = "end", !.heart[r] = "off"]

\* giveBack: the heart stops, and the lock is released. When that fails it is left
\* to its time.
Free(r) ==
    /\ s.at[r] = "free"
    /\ LET t == [Go(s, r, "end") EXCEPT !.heart[r] = "off"]
       IN \/ s' = IF LocksUp(s) THEN Release(t, r) ELSE t
          \/ Can(s, "fail") /\ \E u \in Failed(t, r, "free") : s' = u

RequestSteps(r) ==
    \/ Look(r) \/ Take(r) \/ Again(r) \/ Mark(r) \/ Third(r) \/ Check(r)
    \/ Cancel(r) \/ Answers(r) \/ Add(r) \/ See(r) \/ Writes(r) \/ NotYet(r)
    \/ GiveUp(r) \/ Free(r)

----------------------------------------------------------------------------
\* The heart, time, and what goes wrong.

\* A turn of _keepAlive that failed, or whose no comes late, when a later turn has
\* asked already: a later turn is told what holds.
Fatal == {}
Beat(r) ==
    /\ s.heart[r] = "on" /\ Up(s, r) /\ Can(s, "beat")
    /\ \E what \in {"failed","late"} :
         s' = [Mishap(s) EXCEPT !.heart[r] = IF what \in Fatal THEN "off" ELSE @]
\* A handler that is at it for longer than the heart beats (30 times lockFor).
Long(r) == /\ s.at[r] = "work" /\ s.heart[r] = "on" /\ "long" \in Kinds
           /\ s' = [s EXCEPT !.heart[r] = "long"]
\* Nobody extends the lock, and its time ends.
Expire(k) ==
    LET q == s.own[k]
    IN /\ q # 0 /\ ~Extended(s, q)
       /\ s' = Freed(s, k, CASE s.dead[q] -> "died" [] s.stood[q] -> "stood"
                             [] ~LocksUp(s) -> "away"
                             [] s.heart[q] = "long" /\ s.at[q] = "work" -> "long"
                             [] OTHER -> "")
\* The time of a record ends: the key is as new.
Ends(k) ==
    /\ s.rec[k].kind \in {"full","bare","bad","mark"} /\ Can(s, "end")
    /\ s' = [Mishap(s) EXCEPT
               !.rec[k] = IF @.kind = "bad" THEN [@ EXCEPT !.kind = "old"]
                          ELSE [kind |-> "none", by |-> 0],
               !.did = [r \in R |-> IF s.who[r] = k /\ @[r] \in {"final","kept"}
                                    THEN IF s.rec[k].kind = "bad" THEN "spoilt" ELSE "past"
                                    ELSE @[r]]]
\* A call that its caller gave up is done all the same.
Lands ==
    \E m \in s.air :
      LET t == [s EXCEPT !.air = @ \ {m}]
          r == m.r
      IN s' = CASE m.op = "take" -> IF Takes(t, r) THEN Taken(t, r) ELSE t
                [] m.op = "free" -> Release(t, r)
                [] m.op = "mark" -> IF Adds(t, r) THEN Put(t, r, "mark") ELSE t
                [] m.op = "add" -> IF Adds(t, r) THEN Put(t, r, t.ans[r]) ELSE t
                [] OTHER -> Put(t, r, t.ans[r])
\* The node dies, or stands still and goes on: its lock can run out meanwhile.
Dies(r) == /\ s.at[r] \notin {"away","end"} /\ Up(s, r) /\ Can(s, "die")
           /\ s' = [Mishap(s) EXCEPT !.dead[r] = TRUE]
Stands(r) == /\ s.at[r] \notin {"away","end"} /\ Up(s, r) /\ Can(s, "stand")
             /\ s' = [Mishap(s) EXCEPT !.stood[r] = TRUE]
GoesOn(r) == s.stood[r] /\ s' = [s EXCEPT !.stood[r] = FALSE]
\* The store is away for longer than a lock lasts, all of it or the values alone.
Away == /\ s.away = "no" /\ Can(s, "away")
        /\ \E what \in {"all","values"} : s' = [Mishap(s) EXCEPT !.away = what]
Back == s.away # "no" /\ s' = [s EXCEPT !.away = "no"]
\* The store drops a lock or a record before its time, or a record is damaged.
Drops(k) ==
    /\ Can(s, "drop")
    /\ \/ s.own[k] # 0 /\ s' = Freed(Mishap(s), k, "dropped")
       \/ /\ s.rec[k].kind # "none"
          /\ s' = [Mishap(s) EXCEPT
                     !.rec[k] = [kind |-> "none", by |-> 0],
                     !.lost = [r \in R |-> IF s.who[r] = k /\ s.did[r] = "kept"
                                           THEN "dropped" ELSE @[r]]]
Damaged(k) == /\ s.rec[k].kind \in {"full","bare"} /\ Can(s, "damage")
              /\ s' = [Mishap(s) EXCEPT !.rec[k].kind = "bad"]

Next ==
    \/ \E r \in R : \/ Come(r) \/ (Up(s, r) /\ RequestSteps(r)) \/ Beat(r)
                    \/ (Up(s, r) /\ Long(r)) \/ Dies(r) \/ Stands(r) \/ GoesOn(r)
    \/ \E k \in Users : Expire(k) \/ Ends(k) \/ Drops(k) \/ Damaged(k)
    \/ Lands \/ Away \/ Back
Spec == Init /\ [][Next]_s

\* What happens sooner or later. Not that somebody comes, nor that a handler ends:
\* the heart does.
Fair == /\ \A r \in R :
             /\ WF_s(/\ Up(s, r)
                     /\ \/ Look(r) \/ Take(r) \/ Again(r) \/ Mark(r) \/ Third(r)
                        \/ Check(r) \/ Add(r) \/ See(r) \/ Writes(r) \/ Free(r))
             /\ WF_s(Up(s, r) /\ Long(r)) /\ WF_s(GoesOn(r))
        /\ \A k \in Users : WF_s(Expire(k))
        /\ WF_s(Back) /\ WF_s(Lands)
LiveSpec == Spec /\ Fair

----------------------------------------------------------------------------
\* What holds.

\* One key runs its handler once, unless what guarded the run was lost: the node
\* died or stood still, the store was away or dropped it, a clock, or time.
Once == "twice" \notin s.wrong
\* Who has run, or is at it, is guarded: by the lock, or by a record.
Guarded == \A r \in R : s.did[r] \in {"busy","final","kept"} /\ s.lost[r] = "" =>
              \/ Mine(s, r) /\ s.did[r] # "kept"
              \/ Rec(s, r).kind # "none"
\* Nobody gets the answer of another user, route or body.
Own == "of another" \notin s.wrong
\* What a repeat may have got stays the answer of its key: no other takes its place.
Same == "changed" \notin s.wrong
\* The handler of who is told to come back has not begun; who has run it gets
\* what it answered, and nobody else says that.
Told == \A r \in R : /\ s.got[r] \in {"later","kept","last","other"} => s.did[r] = "no"
                     /\ s.did[r] \in {"refused","kept"} => s.got[r] = "own"
\* A last 409 is of a key that was used.
Last == \A r \in R : s.got[r] = "last" => \E q \in R \ {r} : s.did[q] # "no"
\* A lock that nobody extends is one that ends. No key is held for a request that
\* is over by a heart that goes on.
Stops == \A r \in R : s.at[r] = "end" => s.heart[r] = "off"

\* A lock is let go in the end, whatever became of its holder; so who was told
\* to come back finds an answer or a free key.
Frees == \A k \in Users : s.own[k] # 0 ~> s.own[k] = 0
\* A request that does not wait for its handler ends.
Moves == \A r \in R : s.at[r] \notin {"away","work","end"} /\ ~s.dead[r] ~>
                      s.at[r] \in {"work","end"} \/ s.dead[r]

\* What is to be reached all the same (witnesses.sh): each is broken somewhere.
\* The handler ran twice for one key since ...
NotDied == "died" \notin s.causes          \* its node died before the record was there,
NotStood == "stood" \notin s.causes        \* its node stood still,
NotAway == "away" \notin s.causes          \* the store was away for longer than the lock lasts,
NotLong == "long" \notin s.causes          \* it took longer than the heart beats,
NotDropped == "dropped" \notin s.causes    \* the store dropped the lock or the record,
NotGaveUp == "gave up" \notin s.causes     \* the store was away for longer than the tries,
NotClock == "clock" \notin s.causes        \* the clock of a node was ahead.
\* Others: a repeat gets the answer, a last 409, a 422; a request that lost its lock
\* finds the record of another, and leaves it.
NotReplayed == \A r \in R : s.got[r] # "kept"
NotLast == \A r \in R : s.got[r] # "last"
NotOther == \A r \in R : s.got[r] # "other"
NotOvertaken == \A r \in R : ~(s.did[r] = "kept" /\ Known(s, r) /\ Rec(s, r).by # r)
\* The place of a damaged record whose time is over is taken, and the key runs.
NotAnew == \A r \in R : ~(s.did[r] = "kept" /\ \E q \in R : s.did[q] = "spoilt")
====
