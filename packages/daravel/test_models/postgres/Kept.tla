-------------------------------- MODULE Kept --------------------------------
EXTENDS Naturals

(* Statements that two connections of a pool keep, and a table that changes
   without an error to tell it. A new generation (PgStatements), which is of the
   whole pool, forgets all that is kept. One lasts a minute: two ticks here. *)
CONSTANTS Ticks, Changes
Minute == 2
Conn == {1,2}
VARIABLES now, since,
          kept,    \* of each connection: the table that its statement saw
          table,   \* what the others see: 0, 1, ...
          at,      \* when it became so
          tx,      \* the table within the open transaction of connection 1
          wrong
vars == <<now, since, kept, table, at, tx, wrong>>

None == 99
Init ==
    /\ now = 0 /\ since = 0 /\ table = 0 /\ at = [v \in 0..Changes |-> 0]
    /\ kept = [n \in Conn |-> None]
    /\ tx = None /\ wrong = {}

Tick == now < Ticks /\ now' = now + 1 /\ UNCHANGED <<since,kept,table,at,tx,wrong>>

Forgotten == [n \in Conn |-> None]
\* What connection n finds. A table of its own transaction is 50 and more.
Sees(n) == IF n = 1 /\ tx # None THEN tx ELSE table
\* How long the next version after the one it saw has been there for all. Of a
\* change by this pool, or one never committed, not a moment is allowed.
Old(n,saw) ==
    IF saw = Sees(n) THEN "no"
    ELSE IF saw < 50 /\ Sees(n) < 50 /\ saw < Sees(n) /\ at[saw + 1] # None
         THEN IF now - at[saw + 1] < Minute THEN "young" ELSE "minute"
    ELSE "own"
\* _writeTo with _keeps: renew first.
Run(n) ==
    /\ LET due == now - since >= Minute                          \* age fence
           old == IF due THEN Forgotten ELSE kept
           saw == IF old[n] = None THEN Sees(n) ELSE old[n]
       IN /\ since' = IF due THEN now ELSE since
          /\ kept' = [old EXCEPT ![n] = saw]
          /\ wrong' = wrong \cup {Old(n,saw)}
    /\ UNCHANGED <<now,table,at,tx>>

\* Another process.
Change ==
    /\ tx = None /\ table < Changes
    /\ table' = table + 1 /\ at' = [at EXCEPT ![table + 1] = now]
    /\ UNCHANGED <<now,since,kept,tx,wrong>>
\* _commandComplete: ALTER, and then the end of the transaction.
Alter ==
    /\ tx = None /\ table < Changes /\ tx' = 50 + table
    /\ kept' = Forgotten                                         \* alter fence
    /\ UNCHANGED <<now,since,table,at,wrong>>
Commit ==
    /\ tx # None /\ tx' = None /\ table' = table + 1
    /\ at' = [at EXCEPT ![table + 1] = None]
    /\ kept' = Forgotten                                         \* commit fence
    /\ UNCHANGED <<now,since,wrong>>
Rollback ==
    /\ tx # None /\ tx' = None
    /\ kept' = Forgotten                                         \* rollback fence
    /\ UNCHANGED <<now,since,table,at,wrong>>

Next == Tick \/ Change \/ Alter \/ Commit \/ Rollback \/ \E n \in Conn : Run(n)
        \/ (now = Ticks /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars

WithinAMinute == "minute" \notin wrong
OwnAtOnce == "own" \notin wrong
\* What is not promised: it is reached.
AtOnce == "young" \notin wrong
=============================================================================
