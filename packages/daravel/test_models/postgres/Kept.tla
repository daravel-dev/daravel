-------------------------------- MODULE Kept --------------------------------
EXTENDS Naturals

(* Statements that two connections of a pool keep, and a table that changes
   without an error to tell it. A generation (PgStatements) is of the whole pool.
   Another begins when this pool changes a table: then all that is kept is
   prepared again. And when it is a minute old, two ticks here: then too, but
   not what a transaction uses already. *)
CONSTANTS Ticks, Changes
Minute == 2
Conn == {1,2}
Stmt == {"insert","select"}
VARIABLES now, since,
          kept,    \* of each connection and statement: the table that it saw
          aged,    \* whether a generation has begun for its age since then
          table,   \* what the others see: 0, 1, ...
          at,      \* when it became so; None for a change by this pool
          tx,      \* the transaction of connection 1: whether it is open, when it
                   \* first used what is kept, the table that it has changed
                   \* itself, and which one each of its statements has used
          wrong
vars == <<now, since, kept, aged, table, at, tx, wrong>>

None == 99
Forgotten == [n \in Conn |-> [q \in Stmt |-> None]]
Young == [n \in Conn |-> [q \in Stmt |-> FALSE]]
Unused == [q \in Stmt |-> None]
NoTx == [open |-> FALSE, began |-> None, own |-> None, used |-> Unused]
Init ==
    /\ now = 0 /\ since = 0 /\ table = 0 /\ at = [v \in 0..Changes |-> 0]
    /\ kept = Forgotten /\ aged = Young
    /\ tx = NoTx /\ wrong = {}

Tick == now < Ticks /\ now' = now + 1 /\ UNCHANGED <<since,kept,aged,table,at,tx,wrong>>

\* What connection n finds. A table of its own transaction is 50 and more.
Sees(n) == IF n = 1 /\ tx.own # None THEN tx.own ELSE table
\* How long before the moment ref the next version after the one it saw has been
\* there for all. Of a change by this pool, or one never committed, not a moment
\* is allowed.
Old(n,saw,ref) ==
    IF saw = Sees(n) THEN "no"
    ELSE IF saw < 50 /\ Sees(n) < 50 /\ saw < Sees(n) /\ at[saw + 1] # None
         THEN IF at[saw + 1] + Minute > ref THEN "young" ELSE "minute"
    ELSE "own"

\* _writeTo with _keeps. PgStatements.now, which a transaction asks once, as its
\* first statement that is kept goes out (_WireTransaction.since); then isGood.
Run(n,q) ==
    /\ LET inTx == n = 1 /\ tx.open
           isFirst == tx.began = None                            \* steady fence
           asks == ~inTx \/ isFirst                              \* first fence
           due == asks /\ now - since >= Minute                  \* age fence
           older == IF due THEN [m \in Conn |-> [p \in Stmt |-> kept[m][p] # None]] ELSE aged
           \* For the transaction too it is too old for good.
           old == [kept EXCEPT ![n] = [p \in Stmt |->
                     IF asks /\ (inTx \/ p = q) /\ older[n][p] THEN None ELSE @[p]]]
           saw == IF old[n][q] = None THEN Sees(n) ELSE old[n][q]
           began == IF inTx /\ tx.began # None THEN tx.began ELSE now
       IN /\ since' = IF due THEN now ELSE since
          /\ kept' = [old EXCEPT ![n][q] = saw]
          /\ aged' = [older EXCEPT ![n] = [p \in Stmt |-> @[p] /\ old[n][p] # None]]
          /\ wrong' = wrong \cup {Old(n,saw,began)}
                \cup (IF inTx /\ tx.used[q] \notin {None,saw} THEN {"moved"} ELSE {})
          /\ tx' = IF inTx THEN [tx EXCEPT !.began = began, !.used[q] = saw] ELSE tx
    /\ UNCHANGED <<now,table,at>>

\* Another process, also while the transaction is open: a table of the same name
\* in an earlier schema waits for no lock.
Change ==
    /\ tx.own = None /\ table < Changes
    /\ table' = table + 1 /\ at' = [at EXCEPT ![table + 1] = now]
    /\ UNCHANGED <<now,since,kept,aged,tx,wrong>>

\* _commandComplete: ALTER, and then the end of the transaction. What it has used
\* before counts no more.
Alter ==
    /\ tx.own = None /\ table < Changes
    /\ tx' = [NoTx EXCEPT !.open = TRUE, !.own = 50 + table, !.began = tx.began]
    /\ kept' = Forgotten                                         \* alter fence
    /\ aged' = Young
    /\ UNCHANGED <<now,since,table,at,wrong>>
\* The other connection, in one statement.
AlterElsewhere ==
    /\ tx.own = None /\ table < Changes
    /\ table' = table + 1 /\ at' = [at EXCEPT ![table + 1] = None]
    /\ tx' = [tx EXCEPT !.used = Unused]
    /\ kept' = Forgotten                                         \* elsewhere fence
    /\ aged' = Young
    /\ UNCHANGED <<now,since,wrong>>
Begin ==
    /\ ~tx.open /\ tx' = [NoTx EXCEPT !.open = TRUE]
    /\ UNCHANGED <<now,since,kept,aged,table,at,wrong>>
End == tx.open /\ tx.own = None /\ tx' = NoTx
    /\ UNCHANGED <<now,since,kept,aged,table,at,wrong>>
Commit ==
    /\ tx.own # None /\ tx' = NoTx /\ table' = table + 1
    /\ at' = [at EXCEPT ![table + 1] = None]
    /\ kept' = Forgotten                                         \* commit fence
    /\ aged' = Young
    /\ UNCHANGED <<now,since,wrong>>
Rollback ==
    /\ tx.own # None /\ tx' = NoTx
    /\ kept' = Forgotten                                         \* rollback fence
    /\ aged' = Young
    /\ UNCHANGED <<now,since,table,at,wrong>>

Next == \/ Tick \/ Change \/ Alter \/ AlterElsewhere
        \/ Begin \/ End \/ Commit \/ Rollback
        \/ \E n \in Conn, q \in Stmt : Run(n,q)
        \/ (now = Ticks /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars

\* Inside a transaction: a minute before it began.
WithinAMinute == "minute" \notin wrong
OwnAtOnce == "own" \notin wrong
\* A statement of a transaction goes by one table, unless this pool changes it.
Steady == "moved" \notin wrong
\* What is not promised: each is reached.
AtOnce == "young" \notin wrong
OneTable ==
    \A p, q \in Stmt : None \notin {tx.used[p],tx.used[q]} => tx.used[p] = tx.used[q]
=============================================================================
