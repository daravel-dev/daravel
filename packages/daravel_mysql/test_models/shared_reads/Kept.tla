-------------------------------- MODULE Kept --------------------------------
EXTENDS Naturals, Sequences, FiniteSets

(* The prepared statements that one connection keeps, and the numbers by which
   the server knows them.
     cache   those kept, the least recently used first: text, number, since when,
             and gen, which one of all that were ever prepared
     closes  the numbers to be closed, in front of what is sent next
     wire    what was sent and the server has not come to
     table   the server: each number, and which one it stands for (0: none)
     made    how many were prepared
     b       the batch that is being made up, and since when *)
CONSTANTS Texts, Ids, Cap, Share, Ticks, Minute, Sends
VARIABLES cache, closes, wire, table, made, b, now, want, left, bad
vars == <<cache, closes, wire, table, made, b, now, want, left, bad>>
None == "none"

Init ==
    /\ cache = <<>> /\ closes = <<>> /\ wire = <<>> /\ table = [n \in Ids |-> 0] /\ made = 0
    /\ b = [on |-> FALSE, at |-> 0, line |-> <<>>] /\ now = 0
    /\ want = [text |-> None, again |-> FALSE] /\ left = Sends /\ bad = {}

IdsOf(line) == [n \in DOMAIN line |-> line[n].id]
Range(line) == {line[n] : n \in DOMAIN line}
Close(ids) == [n \in DOMAIN ids |-> [do |-> "close", id |-> ids[n], gen |-> 0]]
Rest(text) == SelectSeq(cache, LAMBDA e : e.text # text)
Has(text) == \E e \in Range(cache) : e.text = text
Of(text) == CHOOSE e \in Range(cache) : e.text = text
Old(e, at) == at - e.since >= Minute                             \* age fence
Free == wire = <<>> /\ want.text = None
\* MySQLConnection._send: the closes go first, in the same write.
Send(what, first) == wire' = Close(first) \o what /\ closes' = <<>>
Run(e) == [do |-> "run", id |-> e.id, gen |-> e.gen]

Tick == now < Ticks /\ now' = now + 1
        /\ UNCHANGED <<cache,closes,wire,table,made,b,want,left,bad>>

\* _getOrCreateAutoPreparedStmt, _knownStmt: one read alone, or a write.
One(text) ==
    /\ Free /\ ~b.on /\ left > 0 /\ left' = left - 1
    /\ IF Has(text) /\ ~Old(Of(text), now)
       THEN /\ cache' = Append(Rest(text), Of(text))
            /\ Send(<<Run(Of(text))>>, closes)
            /\ bad' = IF now - Of(text).since >= Minute THEN bad \cup {"old"} ELSE bad
            /\ UNCHANGED want
       ELSE /\ cache' = Rest(text)                            \* anew fence
            /\ Send(<<[do |-> "prepare", id |-> 0, gen |-> 0]>>,
                    IF Has(text) THEN Append(closes, Of(text).id) ELSE closes)
            /\ want' = [text |-> text, again |-> FALSE] /\ UNCHANGED bad
    /\ UNCHANGED <<table,made,b,now>>

\* The server: in the order of the wire. A number may be given again.
Serve ==
    /\ wire # <<>> /\ Head(wire).do # "prepare"
    /\ LET m == Head(wire) IN
       /\ wire' = Tail(wire)
       /\ IF m.do = "close" THEN table' = [table EXCEPT ![m.id] = 0] /\ UNCHANGED bad
          ELSE /\ bad' = IF table[m.id] = 0 THEN bad \cup {"closed"}
                         ELSE IF table[m.id] # m.gen THEN bad \cup {"other"} ELSE bad
               /\ UNCHANGED table
    /\ UNCHANGED <<cache,closes,made,b,now,want,left>>
Evicted(line) == IF Len(line) > Cap                              \* cap fence
                 THEN 1 ELSE 0
Prepared ==
    /\ wire # <<>> /\ Head(wire).do = "prepare"
    /\ \E id \in {n \in Ids : table[n] = 0} :
       LET e == [text |-> want.text, id |-> id, since |-> now, gen |-> made + 1]
           all == Append(cache, e)
           out == Evicted(all) IN
       /\ table' = [table EXCEPT ![id] = made + 1] /\ made' = made + 1
       /\ cache' = SubSeq(all, out + 1, Len(all))
       \* Then it runs; what was put out is closed in front of it.
       /\ Send(<<Run(e)>>, closes \o IdsOf(SubSeq(all, 1, out)))  \* leak fence
    /\ want' = [text |-> None, again |-> FALSE] /\ UNCHANGED <<b,now,left,bad>>
\* _prepareMakingRoom: the server has no room (1461). Half of them are closed,
\* and it is asked once more; the second time it is an error.
Refused ==
    /\ wire # <<>> /\ Head(wire).do = "prepare"
    /\ IF cache = <<>> \/ want.again
       THEN /\ wire' = <<>> /\ want' = [text |-> None, again |-> FALSE]
            /\ UNCHANGED <<cache,closes>>
       ELSE LET half == (Len(cache) + 1) \div 2 IN
            /\ cache' = SubSeq(cache, half + 1, Len(cache))              \* room fence
            /\ Send(wire, closes \o IdsOf(SubSeq(cache, 1, half)))
            /\ want' = [want EXCEPT !.again = TRUE]
    /\ UNCHANGED <<table,made,b,now,left,bad>>

\* readTogether, ReadBatch.add: all go by the time at which it was begun, for
\* the closes go out in front of all of them.
Begin ==
    /\ Free /\ ~b.on /\ left > 0
    /\ b' = [on |-> TRUE, at |-> now, line |-> <<>>]
    /\ UNCHANGED <<cache,closes,wire,table,made,now,want,left,bad>>
Add(text) ==
    /\ b.on /\ Len(b.line) < Share /\ Has(text)
    /\ LET e == Of(text)  at == b.at IN                          \* since fence
       IF Old(e, at)
       THEN cache' = Rest(text) /\ closes' = Append(closes, e.id) /\ UNCHANGED b
       ELSE cache' = Append(Rest(text), e) /\ b' = [b EXCEPT !.line = Append(@, e)]
            /\ UNCHANGED closes
    /\ UNCHANGED <<wire,table,made,now,want,left,bad>>
\* ReadBatch.send; with one read only nothing is sent, and it runs alone.
Go ==
    /\ b.on /\ b' = [on |-> FALSE, at |-> 0, line |-> <<>>]
    /\ IF Len(b.line) > 1
       THEN /\ Send([n \in DOMAIN b.line |-> Run(b.line[n])], closes)  \* front fence
            /\ left' = left - 1
       ELSE UNCHANGED <<wire,closes,left>>
    /\ bad' = IF Len(b.line) > 1 /\ \E n \in DOMAIN b.line : b.at - b.line[n].since >= Minute
              THEN bad \cup {"old"} ELSE bad
    /\ UNCHANGED <<cache,table,made,now,want>>

\* _invalidateAutoPreparedStmts: a statement that changes the schema, or USE.
Alter ==
    /\ Free /\ ~b.on /\ left > 0 /\ left' = left - 1
    /\ cache' = <<>> /\ closes' = closes \o IdsOf(cache)         \* alter fence
    /\ UNCHANGED <<wire,table,made,b,now,want,bad>>

Next ==
    \/ Tick \/ Serve \/ Prepared \/ Refused \/ Begin \/ Go \/ Alter
    \/ \E text \in Texts : One(text) \/ Add(text)
    \/ (Free /\ ~b.on /\ left = 0 /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* Nothing runs under a number that was closed, or that was given again.
NotClosed == "closed" \notin bad
OwnNumber == "other" \notin bad
WithinAMinute == "old" \notin bad
\* No more are kept than allowed, and none is left behind on the server.
Few == Len(cache) <= Cap
NoneLeft == wire = <<>> => {n \in Ids : table[n] # 0} = Range(IdsOf(cache)) \cup Range(closes)
Once == \A m, n \in DOMAIN cache : m # n => cache[m].text # cache[n].text /\ cache[m].id # cache[n].id
=============================================================================
