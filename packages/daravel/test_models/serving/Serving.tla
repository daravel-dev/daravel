-------------------------- MODULE Serving --------------------------
\* Requests at one worker, from the moment they are handed over: the line for
\* the event loop (LoopLine), the gate for a handler (HandlerGate), the line of
\* the refusals (RefusalLine) and the stop (ServerEngine._drain). README.md
\* tells how to read it.
EXTENDS Integers, Sequences, FiniteSets
CONSTANTS N,        \* requests; they come in the order of their numbers
          Engines,  \* of {"io","transport"}
          Places,   \* handlers at once; 0: no limit, and no gate
          Mosts,    \* with HTTP_MAX_CONCURRENCY=auto its upper bound; 0: fixed
          Caps,     \* HTTP_MAX_IN_FLIGHT; 0: none
          Delays,   \* whether HTTP_MAX_QUEUE_DELAY may refuse somebody
          Probes,   \* of {TRUE}, {FALSE} or both: may the last be a probe
          Mishaps,  \* clients that go, and requests that fail, at most
          Notes     \* whether it is noted what only the witnesses ask
VARIABLE s
R == 1..N
Came(t) == {r \in R : t.at[r] # "away"}
Noted(l) == IF Notes THEN {l[i] : i \in 1..Len(l)} ELSE {}

----------------------------------------------------------------------------
\* What the code asks.

Stopping(t) == t.phase # "open"
\* ServerEngine._isOver
Over(t) == t.forced \/ t.cutOff \/ t.over
\* ServerEngine._isFull
Full(t) == t.cap > 0 /\ t.inFlight >= t.cap
\* HandlerGate.isAtMost, _hasTurn
AtMost(t) == t.most > 0 /\ t.running + t.aside >= t.most
HasTurn(t) == t.running < t.limit /\ ~AtMost(t)
\* Who passes the gate: not a probe.
Exempt(t, r) == r = N /\ t.probe
Gated(t, r) == t.places > 0 /\ ~Exempt(t, r)

----------------------------------------------------------------------------
\* What it does. Each of these makes another state of one, so that a step may
\* be made of several, as a run of the event loop is.

Wrong(t, what) == [t EXCEPT !.wrong = @ \cup {what}]

\* The client of r gets its answer ("yes") or its refusal ("no"), or it is gone and
\* nobody does ("cut").
Give(t, r, what) ==
    IF t.end[r] = "none" THEN [t EXCEPT !.end[r] = what]
    ELSE IF t.end[r] = "cut" THEN t
    ELSE Wrong(t, "twice")

Mishap(t) == [t EXCEPT !.mishaps = @ - 1]
\* Nothing more happens with r. Which of them ended how makes no difference any
\* more, only that this one has [had], and what there was among them [ends].
Done(t, r) == [t EXCEPT !.at[r] = "gone",
                        !.end[r] = IF @ = "none" THEN @ ELSE "had",
                        !.ends = IF Notes THEN @ \cup ({t.end[r]} \ {"none"})
                                  ELSE @]
\* It fails, and its connection is closed for that.
LetGo(t, r) == Done([Mishap(t) EXCEPT !.end[r] = "cut"], r)

\* The server lets go of all connections: to be done when the time is over,
\* when the stop is forced or the transport failed, or when nobody is left.
CutAll(t) ==
    LET left == {r \in Came(t) : t.end[r] = "none"}
        u == [t EXCEPT !.end = [r \in R |-> IF r \in left THEN "cut" ELSE @[r]]]
    IN IF t.forced \/ t.failed \/ left = {} THEN u
       ELSE IF ~t.over THEN Wrong(u, "cut in time")
       ELSE IF ~t.rushed /\ \E r \in left : t.at[r] \in {"line","untold"}
       THEN Wrong(u, "not told") ELSE u

\* Nobody is let in any more: what the server went by until now makes no difference.
Judged(t) == [t EXCEPT !.half = FALSE, !.gone = TRUE, !.late = TRUE,
                       !.rest = FALSE, !.waited = FALSE]

\* ServerEngine._lookIdle
LookIdle(t) ==
    IF t.inFlight = 0 /\ t.line = <<>> /\ t.idle = "wait"
    THEN [t EXCEPT !.idle = "done"] ELSE t

\* HandlerGate._letIn
RECURSIVE NextIn(_)
NextIn(t) ==
    IF t.gate = <<>> \/ ~HasTurn(t) THEN t
    ELSE NextIn([t EXCEPT !.at[Head(t.gate)] = "woken", !.gate = Tail(@),
                          !.running = @ + 1])

\* HandlerGate.leave
Leave(t, r) ==
    IF ~Gated(t, r) THEN t
    ELSE IF t.at[r] = "aside" THEN NextIn([t EXCEPT !.aside = @ - 1])
    ELSE NextIn([t EXCEPT !.running = @ - 1])

\* A handler begins.
Start(t, r) ==
    LET u == [t EXCEPT !.at[r] = "work"]
    IN IF Over(t) THEN Wrong(u, "begun at the end") ELSE u

\* ServerEngine._letIn, ServerEngine._admit, HandlerGate.enter
LetIn(t, r) ==
    LET u == [t EXCEPT !.inFlight = @ + 1]
        v == IF ~Gated(t, r) THEN Start(u, r)
             ELSE IF HasTurn(u) THEN Start([u EXCEPT !.running = @ + 1], r)
             ELSE [u EXCEPT !.at[r] = "gate", !.gate = Append(@, r)]
    IN IF Exempt(t, r) THEN v
       ELSE IF t.late THEN Wrong(v, "let in too late")
       ELSE IF Full(t) THEN Wrong(v, "too many")
       ELSE v

\* ServerEngine._countShed, GracefulServerSocket.refuseRest: in the stop one
\* refusal is the first of all [rest], unless
\* it was at the door or HTTP_MAX_IN_FLIGHT alone was the reason.
Counted(t, isAtDoor) ==
    LET u == IF t.rest /\ ~isAtDoor /\ ~Full(t)
             THEN [t EXCEPT !.late = TRUE] ELSE t
    IN IF t.delay \/ Full(t) \/ t.late \/ Over(t) THEN u
       ELSE Wrong(u, "refused in time")

\* ServerEngine._shedRequest, _refuseExchange, RefusalLine.add: told at once,
\* or when there is time for it. [now] is whether there is.
Refuse(t, r, isAtDoor, now) ==
    LET v == Counted(t, isAtDoor)
        u == IF Exempt(t, r) /\ ~Over(t) THEN Wrong(v, "probe") ELSE v
    IN IF Stopping(t) \/ (now /\ t.untold = <<>>)
       THEN [u EXCEPT !.at[r] = "told"]
       ELSE [u EXCEPT !.at[r] = "untold", !.untold = Append(@, r),
                      !.tells = TRUE]

\* dart:io looks at the clock itself, where somebody is let in
\* (ServerEngine._endOverdue): all connections go at once.
Overdue(t) == IF t.engine = "io" /\ t.over THEN CutAll(t) ELSE t

----------------------------------------------------------------------------
\* The steps.

Init ==
    \E e \in Engines, p \in Places, m \in Mosts, c \in Caps, d \in Delays,
       b \in Probes :
      /\ m = 0 \/ (p > 0 /\ m >= p)
      /\ s = [engine |-> e, places |-> p, most |-> m, cap |-> c, delay |-> d,
              probe |-> b,
              at |-> [r \in R |-> "away"], end |-> [r \in R |-> "none"],
              line |-> <<>>, turn |-> FALSE,
              limit |-> p, gate |-> <<>>, running |-> 0, aside |-> 0,
              untold |-> <<>>, tells |-> FALSE,
              inFlight |-> 0,
              phase |-> "open", waited |-> FALSE, rest |-> FALSE, stood |-> {},
              half |-> FALSE, gone |-> FALSE, late |-> FALSE,
              over |-> FALSE, rushed |-> FALSE, ends |-> {},
              forced |-> FALSE, failed |-> FALSE, cutOff |-> FALSE,
              closed |-> FALSE, idle |-> "none", dones |-> 0, mishaps |-> Mishaps,
              wrong |-> {}]

\* LoopLine.add
Wait(t, r) == [t EXCEPT !.at[r] = "line", !.line = Append(@, r), !.turn = TRUE]

\* ServerEngine._handle, _handleExchange. Somebody in line means that all wait,
\* or are refused at the door; on a transport also as who comes with nobody there,
\* where the server was full as this turn of the loop began, or is behind.
\* Nobody there: the loop is behind, or a handful has come before in this turn
\* (then one waits all the same), or not.
Come(r) ==
    /\ s.at[r] = "away" /\ (r > 1 => s.at[r-1] # "away")
    /\ ~s.closed /\ s.phase \in {"open","accepting","grace","closing"}
    /\ \E now \in BOOLEAN :
         \/ /\ Over(s) /\ s' = Refuse(Overdue(s), r, FALSE, now)
         \/ /\ ~Over(s) /\ Exempt(s, r) /\ now /\ s' = LetIn(s, r)
         \/ /\ ~Over(s) /\ ~Exempt(s, r) /\ now /\ s' = Wait(s, r)
         \/ /\ ~Over(s) /\ ~Exempt(s, r) /\ s.line # <<>> /\ s.delay
            /\ s' = Refuse(s, r, TRUE, now)
         \/ /\ ~Over(s) /\ ~Exempt(s, r) /\ s.line # <<>>
            /\ s.engine = "transport" /\ (Full(s) \/ s.delay)
            /\ s' = Refuse(s, r, FALSE, now)
         \/ /\ ~Over(s) /\ ~Exempt(s, r) /\ s.line = <<>>
            /\ \/ (Full(s) \/ s.late \/ s.delay) /\ s' = Refuse(s, r, FALSE, now)
               \/ ~Full(s) /\ ~s.late /\ now /\ s' = LetIn(s, r)

\* LoopLine._take, ServerEngine._begin: one of the line. A turn takes several;
\* here each has one of its own, so that anything may come between them.
Turn ==
    /\ s.turn
    /\ LET r == Head(s.line)
           t == [s EXCEPT !.line = Tail(@)]
           Then(u) == LookIdle([u EXCEPT !.turn = u.line # <<>>])
       IN \/ \* It fails as it is begun or refused, and is let go of.
             s.mishaps > 0 /\ s' = Then(LetGo(t, r))
          \/ \* Its client has left, and the transport tells so.
             /\ t.engine = "transport" /\ t.end[r] = "cut"
             /\ s' = Then(Done(t, r))
          \/ /\ Over(t) \/ t.late \/ Full(t) \/ t.delay
             /\ \E now \in BOOLEAN :
                  s' = Then(Refuse(Overdue(t), r, FALSE, now))
          \/ /\ ~(Over(t) \/ t.late \/ Full(t))
             /\ s' = Then(LetIn(t, r))

\* RefusalLine._take. While there is no time for one the turn comes again: that
\* is no step here. Telling may throw. After tellAll nobody is there.
Tell ==
    /\ s.tells
    /\ IF s.untold = <<>> THEN s' = [s EXCEPT !.tells = FALSE]
       ELSE LET r == Head(s.untold)
                Then(u) == [u EXCEPT !.untold = Tail(@),
                                     !.tells = Len(s.untold) > 1]
            IN \/ s' = Then([s EXCEPT !.at[r] = "told"])
               \/ s.mishaps > 0 /\ s' = Then(LetGo(s, r))

\* The refusal is written, by nobody in flight.
Told(r) ==
    /\ s.at[r] = "told"
    /\ s' = Done(Give(s, r, "no"), r)

\* What HandlerGate.enter gave has come: a turn, or none. A handler does not
\* begin once the server has ended meanwhile, and gives its turn back.
Woken(r) ==
    \/ /\ s.at[r] = "woken" /\ ~Over(s) /\ s' = Start(s, r)
    \/ /\ s.at[r] = "woken" /\ Over(s)
       /\ s' = Leave([s EXCEPT !.at[r] = "no"], r)
    \/ /\ s.at[r] = "sent"
       /\ s' = LET t == [s EXCEPT !.at[r] = "no"]
               IN IF Over(s) THEN t ELSE Counted(t, FALSE)

\* HandlerGate.sendAway: by the lag timer, or before a turn is given.
SendAway ==
    /\ s.delay /\ s.gate # <<>>
    /\ s' = [s EXCEPT !.at[Head(s.gate)] = "sent", !.gate = Tail(@)]

\* The handler has answered or thrown, at once or later.
Answers(r) ==
    /\ s.at[r] \in {"work","aside"}
    /\ s' = [Leave(s, r) EXCEPT !.at[r] = "yes"]

\* What it answered is written, or its refusal; or the client is gone.
Written(r) ==
    \/ /\ s.at[r] = "yes" /\ s' = Give([s EXCEPT !.at[r] = "after"], r, "yes")
    \/ /\ s.at[r] = "no" /\ s' = Give([s EXCEPT !.at[r] = "after"], r, "no")

\* The work after the answer is done: ServerEngine._released.
Released(r) ==
    /\ s.at[r] = "after"
    /\ s' = LookIdle(Done([s EXCEPT !.inFlight = @ - 1], r))

Goes(r) ==
    /\ s.at[r] \notin {"away","gone"} /\ s.end[r] = "none"
    /\ s.mishaps > 0 /\ s' = [Mishap(s) EXCEPT !.end[r] = "cut"]

\* HandlerGate.stepAside, and the limit that follows the pool.
Aside(r) ==
    /\ s.most > 0 /\ Gated(s, r) /\ s.at[r] = "work"
    /\ s' = NextIn([s EXCEPT !.at[r] = "aside", !.running = @ - 1,
                             !.aside = @ + 1])
Limit ==
    /\ s.most > 0
    /\ \E n \in 1..s.most : n # s.limit /\ s' = NextIn([s EXCEPT !.limit = n])

----------------------------------------------------------------------------
\* The stop.

\* ServerEngine.stop, up to the first wait of _drain.
Stop ==
    /\ s.phase = "open"
    /\ s' = [s EXCEPT !.phase = "accepting"]
\* stop(force: true), the first or beside another.
Force ==
    /\ ~s.forced /\ s.phase \in {"open","accepting","grace","closing"}
    /\ s' = [Judged(s) EXCEPT !.forced = TRUE, !.phase = IF @ = "open" THEN "accepting" ELSE @,
                              !.idle = IF @ = "wait" THEN "done" ELSE @]
\* The grace begins: SHUTDOWN_DRAIN_DELAY is over, and dart:io accepts nobody else.
\* What comes from now on is on connections that are there. The moment is known
\* from which on the server refuses who has not begun [half]. That one refusal is
\* the first of all [rest] is so on dart:io only if somebody waited now: in line,
\* or for being read.
Grace ==
    /\ s.phase = "accepting" /\ ~s.forced
    /\ \E unread \in BOOLEAN :
         LET io == s.engine = "io"
             waits == io /\ (s.line # <<>> \/ unread)
         IN /\ unread => io /\ s.line = <<>>
            /\ s' = LET t == [s EXCEPT !.phase = "grace", !.half = TRUE,
                                  !.waited = waits, !.rest = waits,
                                  !.stood = IF io THEN Noted(s.line) ELSE {}]
                    IN IF s.over THEN Judged(t) ELSE t
\* It is over. A transport is asked to close, and accepts nobody else.
Closes ==
    /\ s.phase = "grace" /\ ~s.forced
    /\ s' = IF s.engine = "io" THEN [s EXCEPT !.phase = "closing"]
            ELSE [s EXCEPT !.phase = "closing", !.rest = ~s.over,
                           !.stood = Noted(s.line)]
\* The clock: half of the time after the grace has gone by, also in a grace that
\* a late event loop has not ended yet; and all of it has. Neither matters to a
\* stop that is forced. [rushed]: before the
\* line had a turn for each since the server refuses, or in the first phase.
Late == /\ s.phase \in {"grace","closing"} /\ ~s.gone /\ ~s.forced
        /\ s' = [s EXCEPT !.gone = TRUE, !.late = @ \/ s.half]
TimeOver ==
    /\ s.phase \in {"accepting","grace","closing"} /\ ~s.over /\ ~s.forced
    /\ s.phase \in {"grace","closing"} => s.gone
    /\ s' = [Judged(s) EXCEPT !.over = TRUE,
                 !.rushed = s.phase = "accepting"
                            \/ (s.late /\ (s.line # <<>> \/ s.untold # <<>>))]

\* Nobody else comes. A transport says so once each that it has handed over has
\* its end; on dart:io HttpServer.close does, before which all are told that
\* wait for it (RefusalLine.tellAll).
Closed ==
    /\ s.phase = "closing" /\ ~s.closed /\ ~Over(s)
    /\ IF s.engine = "transport"
       THEN /\ \A r \in Came(s) : s.end[r] # "none"
            /\ s' = [s EXCEPT !.closed = TRUE]
       ELSE s' = [s EXCEPT !.closed = TRUE, !.untold = <<>>,
                    !.at = [r \in R |-> IF @[r] = "untold" THEN "told" ELSE @[r]]]
Fails ==
    /\ s.engine = "transport" /\ s.phase = "closing" /\ ~s.closed
    /\ ~s.failed
    /\ s' = [s EXCEPT !.failed = TRUE, !.cutOff = TRUE]
\* It waits for those in flight and in line.
Waits ==
    /\ s.closed /\ s.phase = "closing" /\ s.idle = "none" /\ ~s.forced
    /\ s' = [s EXCEPT !.idle = IF s.inFlight > 0 \/ s.line # <<>>
                               THEN "wait" ELSE "done"]
\* It lets go of what there is: nobody, or the time is over, or it has to. On
\* dart:io the refusals that are being written are waited for before.
Cut ==
    /\ s.phase \in {"accepting","grace","closing"}
    /\ \/ s.over \/ s.failed \/ (s.forced /\ s.idle # "wait")
       \/ s.idle = "done" /\ (s.engine = "io" => \A r \in R : s.at[r] # "told")
    /\ s' = [CutAll(s) EXCEPT !.phase = "cut", !.cutOff = TRUE, !.rushed = FALSE]
\* The end of _drain: HandlerGate.sendAllAway, and [done].
Ended ==
    /\ s.phase = "cut"
    /\ s' = [s EXCEPT !.phase = "ended", !.dones = @ + 1, !.gate = <<>>,
                 !.at = [r \in R |-> IF @[r] = "gate" THEN "sent" ELSE @[r]]]

Next ==
    \/ \E r \in R : Come(r) \/ Told(r) \/ Woken(r) \/ Answers(r) \/ Written(r)
                    \/ Released(r) \/ Goes(r) \/ Aside(r)
    \/ Turn \/ Tell \/ SendAway \/ Limit
    \/ Stop \/ Force \/ Grace \/ Closes \/ Late \/ TimeOver \/ Closed \/ Fails \/ Waits
    \/ Cut \/ Ended
Spec == Init /\ [][Next]_s

\* What the event loop does sooner or later. Not here: that a handler ends, that
\* somebody comes or stops the server.
Fair == /\ WF_s(Turn) /\ WF_s(Tell)
        /\ \A r \in R : WF_s(Told(r)) /\ WF_s(Woken(r)) /\ WF_s(Written(r))
                        /\ WF_s(Released(r))
        /\ WF_s(Grace) /\ WF_s(Closes) /\ WF_s(Late) /\ WF_s(TimeOver) /\ WF_s(Cut) /\ WF_s(Ended)
LiveSpec == Spec /\ Fair

----------------------------------------------------------------------------
\* What holds.

InFlight == {"gate","woken","sent","work","aside","yes","no","after"}

\* One end for each: never a second one, and none is left without at the end.
OneEnd == "twice" \notin s.wrong
NoneLeft == /\ s.phase = "ended" => \A r \in Came(s) : s.end[r] # "none"
            /\ \A r \in R : s.at[r] = "gone" => s.end[r] # "none"
\* The numbers are those of the requests.
Counts ==
    /\ s.inFlight = Cardinality({r \in R : s.at[r] \in InFlight})
    /\ s.running = Cardinality({r \in R : Gated(s, r) /\ s.at[r] \in {"woken","work"}})
    /\ s.aside = Cardinality({r \in R : s.at[r] = "aside"})
\* Never more handlers than places, and never more in flight than may be.
Bounds ==
    /\ s.places > 0 /\ s.most = 0 => s.running <= s.places
    /\ s.most > 0 => s.running + s.aside <= s.most
    /\ "too many" \notin s.wrong
\* A place that is free is taken by who waits for one.
Taken == s.gate # <<>> => ~HasTurn(s)
\* No line stands still.
TurnDue == (s.line # <<>> => s.turn) /\ (s.untold # <<>> => s.tells)
\* Those that wait are in one line, once, in the order they came, and nobody has
\* come before them.
Order ==
    /\ \A q, r \in R : q < r /\ s.at[q] \in {"line","gate"} /\ ~Exempt(s, r)
         => s.at[r] \notin {"woken","work","aside"}
    /\ \A l \in {s.line, s.gate} :
         \A i, j \in 1..Len(l) : i < j => l[i] < l[j]
\* Once the stop refuses it lets in nobody, and at the end nothing begins.
Shut == s.wrong \cap {"let in too late","begun at the end"} = {}
\* Nobody is cut off or refused whom there was time for.
InTime == s.wrong \cap {"cut in time","refused in time"} = {}
\* Nobody is still in line, untold, when the time is over and the connections are
\* closed: unless that came sooner than a turn for each of them after half of it.
Warned == "not told" \notin s.wrong
\* Before that half has gone by the server refuses who has not begun only after it
\* had to refuse one, and on dart:io only if somebody waited as accepting ended.
Each == s.late /\ ~s.gone =>
        s.waited \/ (s.engine = "transport" /\ s.phase # "grace")
\* A health probe is let in whatever there is, until the end, and waits for nobody.
Spared == /\ "probe" \notin s.wrong
          /\ s.probe => s.at[N] \notin {"line","untold","gate","woken","sent"}

\* The stop waits for somebody, or not at all.
Waited == s.idle = "wait" => s.inFlight > 0 \/ s.line # <<>>
\* Force ends that wait at once.
AtOnce == s.forced => s.idle # "wait"
\* At the end nobody waits for a handler that may never answer.
Emptied == s.phase = "ended" => s.gate = <<>>
Once == s.dones = IF s.phase = "ended" THEN 1 ELSE 0

\* It ends, whatever the handlers do; and whoever waits is told or begun.
Stops == s.phase # "open" ~> s.phase = "ended"
Moves == \A r \in R : s.at[r] \in {"line","untold","told","woken","sent"} ~>
                      s.at[r] \notin {"line","untold","told","woken","sent"}

\* What is to be reached all the same (witnesses.sh): each is broken somewhere.
\* Somebody is begun in the stop who stood in line as accepting ended.
NotServed == ~(\E r \in s.stood : s.at[r] = "work")
\* A gentle stop ends in time, and all three have their answer: nobody is
\* refused, or let go of.
NotInPeace == ~(/\ s.phase = "ended" /\ ~s.over /\ ~s.forced /\ ~s.failed
                /\ s.stood # {} /\ s.ends = {"yes"}
                /\ \A r \in R : s.end[r] \in {"yes","had"})
\* The stop waits for one in line alone, whose turn ends it.
NotForLine == ~(s.idle = "wait" /\ s.inFlight = 0)
\* Those that wait for a handler as the server ends are sent away.
NotSentAway == ~(s.phase = "ended" /\ \E r \in R : s.at[r] = "sent")
\* A place was given as the time was over, and is given back.
NotTooLate == ~(\E r \in R : s.at[r] = "woken" /\ Over(s))
\* A refusal waits, and so does another who may be served.
NotBeside == ~(s.untold # <<>> /\ s.line # <<>>)
\* The client went, and its request is still in line.
NotAlone == ~(\E r \in R : s.at[r] = "line" /\ s.end[r] = "cut")
\* A stop with force ends one that waits for a handler at work.
NotForced == ~(s.forced /\ s.idle = "done" /\ s.inFlight > 0)
====
