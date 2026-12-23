------------------------------- MODULE Relay -------------------------------
\* DatabaseBroadcastRelay: writers that take an id and commit in any order, one
\* reader, and one other server that deletes the messages it has seen a minute
\* ago. Times are tenths of a second. The scenes: "flow" (two ids, and time
\* passes), "boot" (the reader starts), "sparse" and "split" (many ids, for
\* the bound on the gaps).
EXTENDS Integers, FiniteSets
CONSTANT Cap \* _mostGaps
VARIABLES scene, now, nextId, openIds, rows, vis, owed, pc, high, gaps,
          looked, asked, polled, seen, twice, came, mark, markAt, early
vars == <<scene, now, nextId, openIds, rows, vis, owed, pc, high, gaps,
          looked, asked, polled, seen, twice, came, mark, markAt, early>>
N == IF scene = "split" THEN 6 ELSE IF scene = "sparse" THEN 2*Cap+2 ELSE 2
Ids == 1..N
\* 4 is a message of the reader's own server.
Remote == IF scene = "split" THEN Ids \ {4} ELSE Ids
Times == IF scene = "flow" THEN {0,10,590,599,601,611,1200,1211} ELSE {0}
Minute == 600
running == pc \in {"missing","tail"}
Gap(a,b,t) == [lo |-> a, hi |-> b, since |-> t]
Range(g) == g.lo..g.hi
Cover(gs) == UNION {Range(g) : g \in gs}
MinId(s) == CHOOSE i \in s : \A j \in s : i <= j
MaxId(s) == CHOOSE i \in s : \A j \in s : i >= j
\* _passed: the oldest gap is forgotten when there are too many.
Pass(gs,a,b,t) ==
  IF b <= a+1 THEN gs ELSE
  LET more == gs \cup {Gap(a+1,b-1,t)}
  IN IF Cardinality(more) > Cap
     THEN more \ {CHOOSE g \in more : g.lo = MinId({h.lo : h \in more})}
     ELSE more
\* _found: what is left of the gap around i.
Found(gs,i) ==
  LET hit == {g \in gs : i \in Range(g)}
  IN (gs \ hit)
     \cup {Gap(g.lo,i-1,g.since) : g \in {h \in hit : h.lo < i}}
     \cup {Gap(i+1,g.hi,g.since) : g \in {h \in hit : i < h.hi}}
RECURSIVE Fill(_,_), Scan(_,_,_,_)
Fill(gs,s) == IF s = {} THEN gs ELSE
  LET i == MinId(s) IN Fill(Found(gs,i),s \ {i})
Scan(gs,a,s,t) == IF s = {} THEN gs ELSE
  LET i == MinId(s) IN Scan(Pass(gs,a,i,t),i,s \ {i},t)

Init ==
  /\ scene \in {"flow","boot","sparse","split"}
  /\ now = 0 /\ nextId = 1 /\ openIds = {} /\ rows = {}
  /\ vis = [i \in 1..(2*Cap+2) |-> 0] /\ owed = {}
  /\ pc = IF scene = "boot" THEN "max" ELSE "missing"
  /\ high = 0 /\ gaps = {} /\ looked = 0 /\ asked = 0 /\ polled = TRUE
  /\ seen = {} /\ twice = FALSE /\ came = [i \in 1..(2*Cap+2) |-> 0]
  /\ mark = {} /\ markAt = 0 /\ early = FALSE
reader == <<scene,pc,high,gaps,looked,asked,seen,twice,came>>
writer == <<scene,now,nextId,openIds,rows,vis,owed>>
pruner == <<mark,markAt,early>>

\* send, in a transaction of its own or of the application's.
Allocate ==
  /\ nextId <= N /\ nextId' = nextId+1 /\ openIds' = openIds \cup {nextId}
  /\ UNCHANGED <<now,rows,vis,owed,polled,reader,pruner>>
\* Owed to the reader: a remote message it has not come past, or came past at
\* most a minute ago (came, which the reader does not use).
Due(i) == i \in Remote /\ running
          /\ (i > high \/ scene # "flow" \/ now - came[i] <= Minute)
Resolve(i,ok) ==
  /\ i \in openIds /\ openIds' = openIds \ {i}
  /\ rows' = IF ok THEN rows \cup {i} ELSE rows
  /\ vis' = IF ok THEN [vis EXCEPT ![i] = now] ELSE vis
  /\ owed' = IF ok /\ Due(i) THEN owed \cup {i} ELSE owed
  /\ UNCHANGED <<nextId,now,polled,reader,pruner>>
\* The reader begins a read between two of these times, and is through with
\* it about a second later: it never stalls for a minute.
Delay ==
  /\ now' \in {t \in Times : t > now /\ \A u \in Times : u <= now \/ t <= u}
  /\ polled \/ (pc = "tail" /\ asked = now /\ now' - now <= 11)
  /\ polled' = FALSE
  /\ UNCHANGED <<nextId,openIds,rows,vis,owed,reader,pruner>>
\* _prune of another server: what it had seen the last time, a minute ago.
Prune ==
  /\ scene = "flow" /\ now - markAt >= Minute
  /\ LET old == {i \in rows : i \in mark} \* mark guard
     IN /\ rows' = rows \ old /\ mark' = rows \ old
        /\ early' = (early \/ \E i \in old : now - vis[i] < Minute)
  /\ markAt' = now
  /\ UNCHANGED <<now,nextId,openIds,vis,owed,polled,reader>>

\* _run: the highest id, then the ids below it, in two statements.
Start ==
  /\ pc = "max" /\ high' = MaxId(rows \cup {0}) /\ pc' = "back"
  /\ UNCHANGED <<writer,polled,pruner,gaps,looked,asked,seen,twice,came>>
Back ==
  /\ pc = "back" /\ pc' = "missing"
  /\ LET ids == rows \cap (1..high)
         front == 0 \* front guard
     IN gaps' = IF ids = {} THEN {} ELSE Scan({},front,ids,now)
  /\ UNCHANGED <<writer,polled,pruner,high,looked,asked,seen,twice,came>>

Hand(s) ==
  LET delivered == {i \in s : i \in Remote} \* origin guard
  IN /\ twice' = (twice \/ (delivered \cap seen # {}))
     /\ seen' = seen \cup delivered
\* _read and _missing: a look for the gaps, all of them once a second, then
\* what is new.
All == now-looked >= 10
Old(g) == now-g.since > Minute
Want == {g \in gaps : All \/ now-g.since < 20}
Missing ==
  /\ pc = "missing" /\ Want # {}
  /\ LET early2 == {} \* last look guard
         found == rows \cap Cover(Want \ early2)
     IN /\ gaps' = Fill({g \in gaps : ~(All /\ Old(g))},found) /\ Hand(found)
  /\ looked' = IF All THEN now ELSE looked
  /\ asked' = now /\ pc' = "tail" /\ polled' = FALSE
  /\ UNCHANGED <<writer,pruner,high,came>>
Tail ==
  /\ pc = "tail" \/ (pc = "missing" /\ Want = {})
  /\ LET fresh == {i \in rows : i > high} \* cursor guard
         t == IF pc = "tail" THEN asked ELSE now
     IN /\ Hand(fresh) /\ high' = MaxId(fresh \cup {high})
        /\ gaps' = Scan(gaps,high,fresh,t)
        /\ came' = [i \in DOMAIN came |->
                      IF i \in high+1..high' /\ i \notin rows THEN t ELSE came[i]]
  /\ asked' = 0 /\ pc' = "missing" /\ polled' = TRUE
  /\ UNCHANGED <<writer,pruner,looked>>
Next == Allocate \/ (\E i \in openIds : Resolve(i,TRUE) \/ Resolve(i,FALSE))
        \/ Delay \/ Prune \/ Start \/ Back \/ Missing \/ Tail
Spec == Init /\ [][Next]_vars

Sound == /\ high \in 0..N /\ Cover(gaps) \subseteq 1..high
         /\ \A g,h \in gaps : g # h => Range(g) \cap Range(h) = {}
\* What holds.
RemoteOnly == seen \subseteq Remote
AtMostOnce == ~twice
Kept == ~early
\* What the reader will not look for again.
Lost == ((owed \ seen) \cap (1..high)) \ Cover(gaps)
Startup == scene = "boot" => Lost = {}
Window == scene = "flow" => Lost = {}
\* What does not: with too many gaps the oldest is forgotten (Eviction), and
\* those that _found splits are not counted (GapLimit).
Eviction == scene = "sparse" => Lost = {}
GapLimit == scene = "split" => Cardinality(gaps) <= Cap
=============================================================================
