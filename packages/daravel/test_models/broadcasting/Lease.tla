------------------------------- MODULE Lease -------------------------------
\* A server A with one presence member, its heartbeat, and the two others that
\* may take it for dead. A may stall, die and start again under its name.
\* One tick is ten seconds. Every action is one statement, one transaction or
\* one script, and names the function it stands for: DatabaseChannelState in
\* cluster.dart, RedisChannelState in daravel_redis' broadcasting.dart.
EXTENDS Naturals
CONSTANTS Store, \* "SQL", "Redis" (one script may have the channel and the
                 \* heartbeat) or "Cluster" (it may not)
          Beats  \* how many heartbeats A sends after its first
SQL == Store = "SQL"
Together == Store = "Redis"
Silent == IF SQL THEN 6 ELSE 3 \* that long a silence, and others may bury
Mute == 3                      \* and that long, and it does not count
NoRow == 9
Others == {1,2}                \* in Redis 1 searches (_sweep), 2 reads (_read)

VARIABLE x
\* life    of A: "up", "dead", "back" (it started again)
\* hb      the age of its heartbeat, at most Silent (in Redis: no key), or
\*         NoRow; ver tells one heartbeat from the other, 0 is _adoptMembers'
\* quiet   how long ago A sent it, by A's own clock, once A is listed too
\* listed  A is on the list of servers (Redis)
\* row     the member's connection: 0, or the _losses of A as it was written
\*         and 1; old is its age without a heartbeat. row2 is the one of A's next life
\* mem     A remembers the connection (_present); view: the clients of the
\*         others show the user; wrong: they were told that the user of a
\*         server left that was not silent
\* a, j    where A's heartbeat and the connection's join or leave are
\* p, s    where the others are, and what they read
\* dead    the search still takes A for dead; looked: it looked in this tick
\* o       the user's other connection, on another server: it leaves once,
\*         and does not count the connections of a server that is silent
\* twice   the connection subscribed again, which it does once
\* tells   who tells the clients of a user who had no entry: A as it has the
\*         reply, or the script that writes it (Redis, without a limit of
\*         members); added: A is to tell it
vars == x
Init ==
  \E pending \in BOOLEAN, tells \in IF SQL THEN {"A"} ELSE {"A","script"} :
    x = [life |-> "up", hb |-> 0, ver |-> 1, beats |-> 0, quiet |-> 0,
         tells |-> tells, added |-> FALSE,
         listed |-> TRUE, row |-> IF pending THEN 0 ELSE 1, old |-> 0,
         row2 |-> FALSE, joined2 |-> FALSE,
         mem |-> ~pending, view |-> ~pending, wrong |-> FALSE,
         losses |-> 0, restores |-> 0, o |-> "on", twice |-> FALSE, had |-> TRUE,
         a |-> "idle", j |-> IF pending THEN "new" ELSE "joined", jl |-> 0,
         p |-> [i \in 0..2 |-> "idle"], s |-> [i \in 0..2 |-> 0],
         dead |-> FALSE, looked |-> TRUE]
\* What no step reads any more is put to one value, or states that are the
\* same would be tried again.
Go(y) ==
  x' = [y EXCEPT !.old = IF SQL /\ y.row # 0 /\ y.hb = NoRow THEN @ ELSE 0,
                 !.quiet = IF SQL THEN 0 ELSE @,
                 !.looked = @ \/ y.p[1] = "idle",
                 !.dead = @ /\ y.p[1] # "idle",
                 !.jl = IF y.j \in {"write","reply"} THEN @ ELSE 0,
                 !.added = @ /\ y.j \in {"new","write","reply"},
                 !.s = [i \in 0..2 |-> IF y.p[i] \in {"idle","finish","recheck"}
                                       THEN 0 ELSE @[i]],
                 !.hb = IF y.life = "back" /\ ~SQL THEN Silent ELSE @]

\* A command arrives within the tick it is sent in, and between taking A off
\* the list and looking at its key once more (_sweep) no tick passes.
Tick ==
  /\ x.p[1] # "recheck" /\ (x.p[1] = "idle" \/ x.looked)
  /\ ~(~SQL /\ x.j = "write") /\ x.a # "register" /\ x.o # "tell"
  /\ \/ x.hb < Silent \/ (~SQL /\ x.quiet < Silent)
     \/ (SQL /\ x.hb = NoRow /\ x.row # 0 /\ x.old < 6)
  /\ x.life = "up" => x.beats < Beats
  /\ Go([x EXCEPT !.hb = IF @ < Silent THEN @+1 ELSE @,
                  !.quiet = IF @ < Silent THEN @+1 ELSE @,
                  !.old = IF @ < 6 THEN @+1 ELSE @, !.looked = FALSE])

\* ---- the heartbeat of A: beat, _restore
Beat ==
  /\ x.life = "up" /\ x.a = "idle" /\ x.beats < Beats /\ x.hb > 0
  /\ IF SQL
     THEN IF x.hb # NoRow
          THEN LET lost == x.hb >= Mute \* mute guard
                   left == IF lost THEN 2 ELSE x.restores
               IN Go([x EXCEPT !.hb = 0, !.ver = x.beats+2, !.beats = @+1,
                               !.losses = IF lost THEN @+1 ELSE @,
                               !.restores = left,
                               !.a = IF left > 0 THEN "scan" ELSE "idle"])
          ELSE Go([x EXCEPT !.a = "insert", !.beats = @+1])
     ELSE LET list == Together \* list guard
          IN Go([x EXCEPT !.had = x.hb < Silent, !.hb = 0, !.listed = @ \/ list,
                          !.beats = @+1, !.a = "register"])
Insert ==
  /\ x.a = "insert"
  /\ LET lost == TRUE \* row guard
     IN Go([x EXCEPT !.hb = 0, !.ver = x.beats+1, !.a = "scan",
                     !.losses = IF lost THEN @+1 ELSE @,
                     !.restores = IF lost THEN 2 ELSE @])
\* _renew: SADD, where the script could not do it, then what the key said.
Register ==
  /\ x.a = "register"
  /\ LET lost == ~x.had \* expiry guard
     IN Go([x EXCEPT !.listed = TRUE, !.quiet = 0, !.had = TRUE,
                     !.losses = IF lost THEN @+1 ELSE @,
                     !.restores = IF lost THEN 2 ELSE @, !.a = "scan"])
Scan ==
  /\ x.a = "scan"
  /\ IF x.restores > 0 /\ x.mem /\ (~SQL \/ x.row = 0 \/ x.restores = 1)
     THEN Go([x EXCEPT !.a = "put"])
     ELSE Go([x EXCEPT !.a = "idle", !.restores = IF @ > 0 THEN @-1 ELSE 0])
Put ==
  /\ x.a = "put"
  /\ LET all == x.restores = 1 \* all guard
     IN Go([x EXCEPT !.row = x.losses+1, !.old = 0, !.a = "check",
                     !.view = IF all \/ x.row = 0 THEN TRUE ELSE @])
Check ==
  /\ x.a = "check"
  /\ LET left == ~x.mem \* left guard
     IN Go([x EXCEPT !.a = "idle", !.restores = @-1,
                     !.row = IF left THEN 0 ELSE @,
                     !.view = IF left THEN FALSE ELSE @])

\* ---- the connection: _join, _write, _leave
\* A connection subscribes again.
Again ==
  /\ x.life = "up" /\ x.j = "joined" /\ ~x.twice
  /\ Go([x EXCEPT !.twice = TRUE, !.j = "again"])
\* It waits for a heartbeat, unless the script looks at that itself, whatever
\* A's clock says, and for a _restore that is at the connection.
Join ==
  /\ x.life = "up" /\ x.j \in {"new","again"}
  /\ LET fresh == Store # "Cluster" \/ x.quiet < Silent \* lease guard
         free == x.j = "new" \/ x.a \notin {"put","check"} \* returning guard
         told == x.j = "again" /\ x.restores > 0 \* again guard
     IN /\ fresh /\ free
        /\ Go([x EXCEPT !.jl = x.losses, !.added = @ \/ told,
                        !.mem = @ /\ x.j = "new", !.j = "write"])
\* On its way as A dies, it arrives all the same.
Write ==
  /\ x.j = "write"
  /\ LET beats == ~Together \/ x.hb < Silent \* key guard
         new == x.row = 0
     IN IF beats
        THEN Go([x EXCEPT !.row = x.jl+1, !.old = 0,
                          !.view = @ \/ (new /\ x.tells = "script"),
                          !.added = @ \/ (new /\ x.tells = "A"),
                          !.j = IF x.life = "up" THEN "reply" ELSE "dead"])
        ELSE Go([x EXCEPT !.j = IF x.life = "up" THEN "new" ELSE "dead",
                          !.added = TRUE])
Reply ==
  /\ x.life = "up" /\ x.j = "reply"
  /\ LET same == x.losses = x.jl \* losses guard
         also == ~same \* told guard
     IN Go([x EXCEPT !.mem = TRUE, !.j = IF same THEN "joined" ELSE "new",
                     !.added = @ \/ also, !.view = @ \/ (same /\ x.added)])
Leave ==
  /\ x.life = "up" /\ x.j = "joined"
  /\ Go([x EXCEPT !.mem = FALSE, !.j = "leave"])
LeaveRead ==
  /\ x.life = "up" /\ x.j = "leave"
  \* A connection A remembers and does not find was deleted by others.
  /\ LET none == x.row = 0 /\ FALSE \* memory guard
     IN Go([x EXCEPT !.j = IF none THEN "gone" ELSE "delete"])
\* In Redis the script that deletes tells it.
LeaveDelete ==
  /\ x.life = "up" /\ x.j = "delete"
  /\ Go([x EXCEPT !.row = 0, !.j = IF SQL THEN "tell" ELSE "gone",
                  !.view = @ /\ SQL])
LeaveTell ==
  /\ x.life = "up" /\ x.j = "tell"
  /\ Go([x EXCEPT !.view = FALSE, !.j = "gone"])

\* ---- A dies, and starts again: _buryEarlierLives, _forgetEarlierLives
Die ==
  /\ x.life = "up"
  /\ Go([x EXCEPT !.life = "dead", !.a = "idle", !.mem = FALSE,
                  !.restores = 0,
                  !.j = IF @ = "write" THEN @ ELSE "dead"])
Restart ==
  /\ x.life = "dead" /\ x.j = "dead"
  /\ IF SQL
     THEN Go([x EXCEPT !.life = "back", !.s[0] = x.ver,
                       !.p[0] = IF x.hb = NoRow THEN "idle" ELSE "bury"])
     ELSE Go([x EXCEPT !.life = "back", !.hb = Silent, !.p[0] = "read"])
Join2 ==
  /\ x.life = "back" /\ x.p[0] = "idle" /\ ~x.joined2
  /\ Go([x EXCEPT !.joined2 = TRUE, !.row2 = TRUE])

\* ---- the user's other connection leaves another server: _leave there
OtherLeaves ==
  /\ x.o = "on" /\ x.life = "up" /\ x.view
  /\ x.hb >= Mute /\ x.row # 0
  /\ Go([x EXCEPT !.o = "tell"])
OtherTells ==
  /\ x.o = "tell"
  /\ Go([x EXCEPT !.o = "off", !.view = FALSE])

\* ---- the others in SQL: prune, _adoptMembers, _bury
Choose(i) ==
  /\ SQL /\ i \in Others /\ x.p[i] = "idle" /\ x.hb # NoRow
  /\ x.hb = Silent \* silence guard
  /\ Go([x EXCEPT !.s[i] = x.ver, !.p[i] = "bury"])
Adopt ==
  /\ SQL /\ x.hb = NoRow /\ x.row # 0 /\ x.old = 6 \* orphan guard
  /\ Go([x EXCEPT !.hb = Silent, !.ver = 0])
\* One transaction, which begins with the row of the heartbeat.
Bury(i) ==
  /\ SQL /\ x.p[i] = "bury"
  /\ LET same == x.hb # NoRow /\ x.ver = x.s[i] \* unchanged guard
         also == FALSE \* name guard
     IN Go([x EXCEPT !.p[i] = "idle", !.hb = IF same THEN NoRow ELSE @,
                     !.wrong = @ \/ (same /\ x.row # 0 /\ x.life = "up"
                                          /\ x.hb < Silent),
                     !.view = IF same /\ x.row # 0 THEN FALSE ELSE @,
                     !.row = IF same THEN 0 ELSE @,
                     !.row2 = @ /\ ~also])

\* ---- the others in Redis: _sweep, _read, _drop
After(i) == IF i = 1 THEN "finish" ELSE "idle"
Start(i) ==
  /\ ~SQL /\ i \in Others /\ x.p[i] = "idle"
  /\ i = 1 => x.listed /\ x.hb = Silent
  /\ i = 2 => x.row # 0
  /\ Go([x EXCEPT !.p[i] = "read", !.dead = IF i = 1 THEN TRUE ELSE @,
                  !.looked = IF i = 1 THEN TRUE ELSE @])
Read(i) ==
  /\ x.p[i] = "read"
  /\ Go([x EXCEPT !.s[i] = x.row,
                  !.p[i] = IF x.row = 0 THEN After(i) ELSE "silent"])
SilentKey(i) ==
  /\ x.p[i] = "silent"
  /\ Go([x EXCEPT !.p[i] = IF x.hb = Silent THEN "drop" ELSE After(i)])
\* One script, which publishes.
Drop(i) ==
  /\ x.p[i] = "drop"
  /\ LET quiet == ~Together \/ x.hb = Silent \* heartbeat guard
         same == x.row = x.s[i] \* entry guard
         hit == quiet /\ same /\ x.row # 0
     IN Go([x EXCEPT !.p[i] = After(i), !.row = IF hit THEN 0 ELSE @,
                     !.wrong = @ \/ (hit /\ x.life = "up" /\ x.hb < Silent),
                     !.view = IF hit THEN FALSE ELSE @])
Look ==
  /\ x.p[1] \notin {"idle","recheck"} /\ ~x.looked
  /\ LET silent == x.hb = Silent \* look guard
     IN Go([x EXCEPT !.looked = TRUE, !.dead = @ /\ silent])
Finish ==
  /\ x.p[1] = "finish"
  /\ Go([x EXCEPT !.listed = @ /\ ~x.dead,
                  !.p[1] = IF x.dead THEN "recheck" ELSE "idle"])
Recheck ==
  /\ x.p[1] = "recheck"
  /\ LET silent == x.hb = Silent \* recheck guard
     IN Go([x EXCEPT !.p[1] = "idle", !.listed = @ \/ ~silent])

Server(i) == Choose(i) \/ Bury(i) \/ Start(i) \/ Read(i) \/ SilentKey(i)
             \/ Drop(i)
Search == Look \/ Finish \/ Recheck
Next == Tick \/ Beat \/ Insert \/ Register \/ Scan \/ Put \/ Check
        \/ Join \/ Again \/ Write \/ Reply \/ Leave \/ LeaveRead
        \/ LeaveDelete \/ LeaveTell \/ OtherLeaves \/ OtherTells
        \/ Die \/ Restart \/ Join2 \/ Adopt \/ Search
        \/ (\E i \in 0..2 : Server(i))
Spec == Init /\ [][Next]_vars
\* Nobody has to read the channel (2), and in SQL one of the two is enough.
Fair == Spec /\ WF_vars(Tick) /\ WF_vars(Write) /\ WF_vars(OtherTells)
             /\ WF_vars(Adopt) /\ WF_vars(Search) /\ (\A i \in 0..1 : WF_vars(Server(i)))

Shape == /\ x.life \in {"up","dead","back"} /\ x.hb \in 0..Silent \cup {NoRow}
         /\ x.row \in 0..(x.losses+1) /\ x.quiet \in 0..Silent
\* The clients are not told that the members of a server left which was not
\* silent. In a cluster they may be, and hear with its heartbeat, which was
\* on its way already, that they are there (Living).
Unharmed == Store = "Cluster" \/ ~x.wrong
\* A server that has said it lives has its members, and the clients show them,
\* whatever the others are about to do; one who left is not put back.
\* The clients that were told so by the user's other connection hear of it with
\* the heartbeat after that.
Settled == x.life = "up" /\ x.a = "idle" /\ x.hb = 0 /\ x.restores < 2
Living == Settled /\ x.j = "joined" =>
            x.row # 0 /\ (x.view \/ (x.o # "on" /\ x.restores > 0))
Left == Settled /\ x.j = "gone" => x.row = 0 /\ ~x.view
Replacement == x.joined2 => x.row2
\* The members of a server that died are found, whenever it dies.
Found == (x.life = "dead" /\ x.j = "dead") ~> (x.row = 0)
\* And the clients told. Broken: it dies in _leave, after the deletion.
Told == (x.life = "dead" /\ x.j = "dead") ~> ~x.view
=============================================================================
