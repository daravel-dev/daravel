----------------------------- MODULE Reconcile -----------------------------
\* A user who comes to a presence channel and leaves it on other servers, a
\* client who watches the channel on this one, and the comparison between: what
\* the store says with what the client was told. A round is two steps, the read
\* and the comparison, and everything else may happen between them. Several
\* users are several of these: a round compares each one for itself.
EXTENDS Naturals, Sequences, FiniteSets
CONSTANTS Together, \* a change of the store and its message are one step (the
                    \* scripts of Redis), or two (SQL, and a join under a limit)
          Here,     \* whether the user may be on this server too, which tells
                    \* its clients at once of who joined with such a script
          Rounds,   \* whether this server compares
          Changes,  \* how often the user comes or leaves
          Drops,    \* how often the relay is away, and what is sent then lost
          Stalls,   \* how often the user's server falls silent
          Losses,   \* how often the store loses what was written to it
          Subs      \* how often the client subscribes
VARIABLE x
vars == x
R == {1,2}  \* rounds
None == [b |-> FALSE, m |-> FALSE, l |-> FALSE, ok |-> TRUE, v |-> 0]
\* there    an entry of the user is in the store; ver counts the changes
\* mute     the server that wrote it is silent: it does not count, and is
\*          not deleted yet; back: it is heard again, and is to tell so
\* lost     the user is there still, and the store has lost the entry
\* own      nothing this server wrote is missing in the store; wary: something
\*          was, so others may not have written theirs again yet; held: the
\*          client was subscribed as the store lost its content
\* here     the user is on this server; echo: what it tells its clients itself
\* out      messages of changes that were not sent yet, q those on their way
\* away     the relay is not subscribed
\* w        the client: "off", "asked" (listening, before the snapshot),
\*          "answered" (the snapshot was taken) or "on"; sub counts
\* early    the messages that wait for the snapshot, snap
\* view     what the client shows; vv: as of which change
\* r, cap   where a round is, and the subscription it is for (0 for none)
\* touched  a message about the user came during the round; got: what it read
\* cut      the relay was away as the client asked, or since
\* older    a round took back something newer; denied: it told that a user
\*          left who is only silent, or lost by the store; short: a round
\*          while nothing else happened left the client with something wrong
Init ==
  x = [there |-> FALSE, ver |-> 0, mute |-> FALSE, back |-> FALSE,
       lost |-> FALSE, own |-> TRUE, wary |-> FALSE, held |-> FALSE,
       here |-> FALSE, echo |-> {}, out |-> {}, q |-> <<>>, away |-> FALSE,
       w |-> "off", sub |-> 0, early |-> <<>>, snap |-> None,
       view |-> FALSE, vv |-> 0,
       r |-> [i \in R |-> "idle"], cap |-> [i \in R |-> 0],
       touched |-> [i \in R |-> FALSE], got |-> [i \in R |-> None],
       still |-> [i \in R |-> FALSE],
       drops |-> 0, stalls |-> 0, losses |-> 0, cut |-> FALSE,
       older |-> FALSE, denied |-> FALSE, short |-> FALSE]
Stay(y) == x' = y
\* A step that is not one of a round.
Go(y) == x' = [y EXCEPT !.still = [i \in R |-> FALSE]]
Max(a, b) == IF a > b THEN a ELSE b
Msg(b, v) == [b |-> b, v |-> v]

\* Sent while the relay is away, nobody hears it.
Sent(y, f) == IF y.away THEN y ELSE [y EXCEPT !.q = Append(@, f)]
Told(y, f) == IF Together THEN Sent(y, f) ELSE [y EXCEPT !.out = @ \cup {f}]
\* What the client knows already is not told again.
Hear(y, f) ==
  IF y.view = f.b THEN [y EXCEPT !.vv = Max(@, f.v)]
  ELSE [y EXCEPT !.view = f.b, !.vv = f.v]
RECURSIVE HearAll(_, _)
HearAll(y, s) == IF s = <<>> THEN y ELSE HearAll(Hear(y, Head(s)), Tail(s))

\* ---- the other servers: _join and _leave, the heartbeat, _restore, _bury
Room == x.ver < Changes + 2 * x.losses
Come ==
  /\ ~x.there /\ ~x.lost /\ Room
  /\ \E h \in {FALSE, Here} :
       Go(Told([x EXCEPT !.there = TRUE, !.ver = @+1, !.here = h,
                         !.echo = IF h THEN @ \cup {Msg(TRUE, x.ver+1)} ELSE @],
               Msg(TRUE, x.ver+1)))
\* A connection of this server leaves after it was told of.
Leave ==
  /\ x.there /\ Room
  /\ x.here => \A f \in x.echo : ~f.b
  /\ Go(Told([x EXCEPT !.there = FALSE, !.ver = @+1, !.mute = FALSE,
                       !.back = FALSE,
                       !.echo = IF x.here THEN @ \cup {Msg(FALSE, x.ver+1)} ELSE @],
             Msg(FALSE, x.ver+1)))
Send(f) == f \in x.out /\ Go(Sent([x EXCEPT !.out = @ \ {f}], f))
Stall ==
  /\ x.there /\ ~x.mute /\ x.stalls < Stalls /\ x.echo = {}
  /\ Go([x EXCEPT !.mute = TRUE, !.back = FALSE, !.stalls = @+1])
Recover == x.mute /\ Go([x EXCEPT !.mute = FALSE, !.back = TRUE])
Restore == x.back /\ Go(Sent([x EXCEPT !.back = FALSE], Msg(TRUE, x.ver)))
Bury ==
  /\ x.mute
  /\ Go(Sent([x EXCEPT !.there = FALSE, !.ver = @+1, !.mute = FALSE],
             Msg(FALSE, x.ver+1)))

\* A Redis that starts again with nothing, and cuts the relay as it does. The
\* servers find their heartbeats gone and write their entries again, unless the
\* user left meanwhile (which is told) or the server died (which nobody tells).
Lose ==
  /\ x.losses < Losses
  /\ Go([x EXCEPT !.there = FALSE, !.ver = @+1, !.lost = @ \/ x.there,
                  !.mute = FALSE, !.back = FALSE, !.losses = @+1,
                  !.away = TRUE, !.q = <<>>, !.cut = TRUE,
                  !.own = x.w \notin {"answered","on"}, !.held = x.w = "on"])
PutBack ==
  /\ x.lost
  /\ Go(Sent([x EXCEPT !.lost = FALSE, !.there = TRUE, !.ver = @+1],
             Msg(TRUE, x.ver+1)))
Left ==
  /\ x.lost
  /\ \/ Go(Told([x EXCEPT !.lost = FALSE, !.ver = @+1], Msg(FALSE, x.ver+1)))
     \/ Go([x EXCEPT !.lost = FALSE])
\* This server finds it too. After a while everybody who lives has.
Beat == ~x.own /\ Go([x EXCEPT !.own = TRUE, !.wary = TRUE])
Calm == x.wary /\ x.own /\ ~x.lost /\ Go([x EXCEPT !.wary = FALSE])

\* ---- the relay
Drop ==
  /\ ~x.away /\ x.drops < Drops
  /\ Go([x EXCEPT !.away = TRUE, !.q = <<>>, !.drops = @+1, !.cut = TRUE])
Return == x.away /\ Go([x EXCEPT !.away = FALSE])
Hand(y, f) ==
  LET z == [y EXCEPT !.touched = [i \in R |-> x.r[i] # "idle"]]
      wait == x.w \in {"asked","answered"} \* early guard
  IN IF wait THEN [z EXCEPT !.early = Append(@, f)]
     ELSE IF x.w = "off" THEN z ELSE Hear(z, f)
Receive == x.q # <<>> /\ Go(Hand([x EXCEPT !.q = Tail(@)], Head(x.q)))
\* This server has the answer of the script. That somebody left it tells itself
\* only while the relay is away, which tells it in the order of the changes.
Echo(f) ==
  /\ f \in x.echo
  /\ LET y == [x EXCEPT !.echo = @ \ {f}]
         told == ~f.b /\ ~x.away \* echo guard
     IN Go(IF told THEN y ELSE Hand(y, f))

\* ---- the client: _subscribe, also of a channel it is on already
\* It waits for a relay that is away, though not for ever.
Ask ==
  /\ x.w \in {"off","on"} /\ x.sub < Subs
  /\ LET ready == ~x.away \* ready guard
     IN Go([x EXCEPT !.w = "asked", !.sub = @+1, !.early = <<>>,
                     !.cut = ~ready, !.held = FALSE])
\* The members a new client is told of are those of servers that are heard.
Answer ==
  /\ x.w = "asked"
  /\ Go([x EXCEPT !.w = "answered", !.own = TRUE,
                  !.snap = [None EXCEPT !.b = x.there /\ ~x.mute, !.v = x.ver]])
Install ==
  /\ x.w = "answered"
  /\ Go(HearAll([x EXCEPT !.w = "on", !.view = x.snap.b, !.vv = x.snap.v,
                          !.early = <<>>, !.snap = None], x.early))
Unsubscribe ==
  /\ x.w = "on" /\ x.sub < Subs
  /\ Go([x EXCEPT !.w = "off", !.own = TRUE, !.view = FALSE, !.vv = 0])

\* ---- the round
Quiet == /\ x.out = {} /\ x.echo = {} /\ x.q = <<>> /\ ~x.away /\ ~x.mute /\ ~x.back
         /\ ~x.lost /\ x.own /\ ~x.wary /\ x.w = "on"
Begin(i) ==
  /\ Rounds /\ x.r[i] = "idle" /\ (i = 1 \/ x.r[1] # "idle")
  /\ LET alone == \A j \in R : x.r[j] = "idle" \* alone guard
     IN alone
  /\ LET on == x.w = "on" \* captured guard
     IN Stay([x EXCEPT !.r[i] = "reading", !.cap[i] = IF on THEN x.sub ELSE 0,
                       !.touched[i] = FALSE, !.still[i] = Quiet])
Read(i) ==
  /\ x.r[i] = "reading"
  /\ LET whole == x.own \* own guard
         calm == ~x.wary \* wary guard
     IN Stay([x EXCEPT !.r[i] = "read",
                       !.got[i] = [b |-> x.there /\ ~x.mute,
                                   m |-> x.there /\ x.mute, l |-> x.lost /\ x.held,
                                   ok |-> whole /\ calm, v |-> x.ver]])
Compare(i) ==
  /\ x.r[i] = "read"
  /\ LET g == x.got[i]
         same == x.w = "on" /\ x.cap[i] = x.sub \* same guard
         free == ~x.touched[i] \* touched guard
         sure == ~g.m \* silent guard
         tell == same /\ free /\ sure /\ g.ok /\ x.view # g.b
     IN Stay([x EXCEPT
          !.r[i] = "idle", !.cap[i] = 0, !.touched[i] = FALSE,
          !.got[i] = None, !.still[i] = FALSE,
          !.view = IF tell THEN g.b ELSE @, !.vv = IF tell THEN g.v ELSE @,
          !.older = @ \/ (tell /\ g.v < x.vv),
          !.denied = @ \/ (tell /\ ~g.b /\ (g.m \/ g.l)),
          !.short = @ \/ (x.still[i] /\ (IF tell THEN g.b ELSE x.view) # x.there)])

Others == Come \/ Leave \/ (\E f \in x.out : Send(f)) \/ Stall \/ Recover
          \/ Restore \/ Bury \/ Lose \/ PutBack \/ Left \/ Beat \/ Calm
Client == Ask \/ Answer \/ Install \/ Unsubscribe
Round == \E i \in R : Begin(i) \/ Read(i) \/ Compare(i)
Relay == Drop \/ Return \/ Receive \/ (\E f \in x.echo : Echo(f))
Next == Others \/ Relay \/ Client \/ Round
Spec == Init /\ [][Next]_vars
\* What was begun goes on, and there is always another round.
Fair == Spec /\ WF_vars(\E f \in x.out : Send(f)) /\ WF_vars(Receive)
             /\ WF_vars(\E f \in x.echo : Echo(f))
             /\ WF_vars(Return) /\ WF_vars(Recover \/ Bury) /\ WF_vars(Restore)
             /\ WF_vars(PutBack \/ Left) /\ WF_vars(Beat) /\ WF_vars(Calm)
             /\ WF_vars(Answer \/ Install) /\ WF_vars(Round)

Shape == /\ x.ver <= Changes + Stalls + 2*Losses
         /\ Len(x.q) <= Changes + 2*Stalls + 2*Losses
         /\ x.mute => x.there /\ ~x.lost
\* A round does not take back something newer, nor a user whose server is only
\* silent; nor, for a client that was subscribed then, one whose entry the store
\* lost and who will be back.
Forward == ~x.older
Patient == ~x.denied
\* One round is enough: after one that began when nothing was on its way, and
\* saw nothing else happen, the client shows what is so.
Enough == ~x.short
\* And there is one: whatever was lost or came in another order.
Mended == <>[](x.w = "on" => x.view = x.there)
\* Without a round, for a client whose relay was not away as it asked, nor
\* since: where the messages are sent with the change, nothing is wrong once all
\* came.
Exact == Quiet /\ ~x.cut => x.view = x.there
=============================================================================
