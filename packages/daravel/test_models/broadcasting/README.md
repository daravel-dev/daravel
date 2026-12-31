# Broadcasting servers, as a model

Five small TLA+ models of what several broadcasting servers do with one
database or one Redis:

- `Lease.tla`: the heartbeat of a server and what it is for. Server A has one
  presence member, who may subscribe a second time; it may stall, die and start
  again under its name, while two others take it for dead and the user's other
  connection leaves a third. `Store` is `SQL`, `Redis` or `Cluster` (a Redis
  Cluster, where no script sees the channel and the heartbeat together).
- `Listing.tla`: Redis only. A channel is taken off the list of channels while
  another server joins it.
- `Presence.tla`: two connections of one user on two servers that live, and who
  hears `member_added` and `member_removed`. In SQL, and in Redis of a join
  under a limit of members; its other joins and its leaves are one script each.
- `Reconcile.tla`: one user who comes and leaves elsewhere, one client who
  watches the channel here, and the comparison between (`_Comparisons`): what
  the store says with what the client was told, read in one step and compared in
  another. Messages come in any order and are lost while the relay is away, the
  user's server falls silent, the store loses what it had. With `Together` a
  change and its message are one step (the scripts of Redis), else two.
- `Relay.tla`: the database relay. Writers commit their ids in any order, one
  server reads them, another prunes.

Every step is one SQL statement, one transaction, one Redis command or one
script of the code, and names the function it stands for. TLC tries every order
of those steps, within the bounds below.

It is a drawing of the code, made by hand. What TLC says holds for the drawing,
within the bounds. Whoever changes one of the functions it names changes the
model as well. That the code does what is drawn is for the tests, which play
the traces against real stores: `cluster_races_test.dart` in daravel and
`broadcasting_races_test.dart` in daravel_redis; those of `Reconcile` with a
store and a relay that lose and swap messages: `presence_reconcile_test.dart`.

`stamps.txt` names the code of each step, with a hash of it. When that code
changes, `dart run tool/models.dart --check` (CI) is red and names the step:
look whether it still does what the code does, change the model if not, run
`./check.sh`, then `--stamp=broadcasting`. A function that a listed one calls
has a line of its own: a new one needs it too. A stamp says that somebody
looked, not that the two agree. (`test_models/pool` in daravel is of the other
kind: it runs the code itself.)

## Running it

```sh
./check.sh                  # all fifteen configurations, beside each other
./check.sh Relay            # one of them
./check.sh Relay.Eviction   # one property, with a shortest trace if broken
./mutants.sh                # each guard is taken out once and must be missed
```

Java 11 or later is needed. `TLA2TOOLS` names a `tla2tools.jar` you have;
without it `check.sh` loads release v1.7.4 once into the user's cache. Either
way its checksum must be a known one. `TLC_WORKERS` (4), `TLC_HEAP` (2g, for
each configuration) and `TLC_TIMEOUT` (465s) can be set.
`TLC_FP` (27) says with which of its 131 functions TLC makes a fingerprint of a
state. With a fixed one, two states that it takes for one are one in every run:
give another now and then.
`.github/workflows/models.yml` runs both scripts every week, and for a pull
request that changes a file here; no test suite does.

## Bounds, states

| Configuration | Bound | Distinct states |
| --- | --- | --- |
| `SQL` | one member, two others, two heartbeats after the first | 207,755 |
| `Redis` | the same | 982,920 |
| `Cluster` | the same | 1,390,519 |
| `SQLFound` | the same, one heartbeat | 25,962 |
| `RedisFound` | the same, one heartbeat | 123,588 |
| `ClusterFound` | the same, one heartbeat | 173,103 |
| `Listing` | one that joins, one that leaves, one server | 7 |
| `ListingCluster` | the same, on a cluster | 26 |
| `Presence` | two connections of one user, one lost reply | 1,115 |
| `Relay` | two ids while time passes; up to six at one moment, two gaps | 29,967 |
| `Rounds` | three changes, two subscriptions; the relay away once, the user's server silent once | 1,648,186 |
| `Mends` | the same, two changes | 58,178 |
| `Scripts` | four changes, three subscriptions; the relay away twice, a silence, no comparison | 611,468 |
| `Losses` | two changes, two subscriptions; the store loses everything once | 750,112 |
| `LossMends` | the same, one subscription | 128,158 |

`check.sh`: under five minutes on 4 cores of a PC, and so is `mutants.sh` (45
mutants). One configuration alone takes a minute at most, with two workers.

Time in `Lease` goes by in ticks of ten seconds. In Redis a command arrives in
the tick it is sent in, and no tick passes between taking a server off the list
and looking at its key again. In `Relay` a read takes about a second, and the
reader never stalls for a minute. In `Reconcile` a message that waits is sent at
some time, a silent server is heard again or buried, and a relay that is away
comes back.

## What holds, within those bounds

- `Unharmed` (`SQL`, `Redis`): nobody is told that the members of a server left
  that was not silent as they were deleted.
- `Living`: a server that has said that it lives has its members, and the
  clients of the others show them, also when it was silent and taken for dead.
  Those who were told that the user left because that server did not count hear
  that they are there with the heartbeat after, or as the connection subscribes
  again.
- `Left`: a member who left meanwhile is not put back, and the clients hear
  that they left.
- `Replacement`: the members of a server that started again stay when its
  earlier life is buried.
- `Found`: the members of a server that died are deleted, whenever it died.
  Under fairness: time goes on and somebody goes on searching.
- `Joined`: a channel that somebody joined is on the list, whoever takes it off
  at that moment. `Listed`, not on a cluster: as soon as the join is written.
- `Fresh`, `OnceHeard`: a client does not hear `member_added` for a user it
  shows. `LastOnly`, `Removed`: `member_removed` comes when no connection of
  the user is left, and it does come, also after a try that lost its reply.
  `CleanClose`: no row stays of a connection that left.
- `RemoteOnly`, `AtMostOnce`: the relay hands on what others wrote, once.
- `Startup`, `Window`: it does not miss a message that is committed within a
  minute of the first look past its id, also when the ids were taken before the
  server started. `Kept`: no message is pruned within a minute of its commit.
- `Mended`: whatever was lost or came in another order, a client shows in the
  end what the store says. `Enough`: that takes one comparison which began when
  nothing was on its way, and saw nothing else happen.
- `Forward`: a comparison does not take back what came after its read.
  `Patient`: it does not tell that a user left whose server is only silent; nor
  one whose entry the store lost, and who will be back, to a client that was
  subscribed by then.
- `Exact` (`Scripts`): where a change and its message are one step, a client
  shows what the store says without any comparison, once every message came. Not
  when the relay was away since it subscribed, or as it did.

## What we do not promise

TLC gives a trace for each. The next comparison mends the first five (`Mended`),
unless it is turned off. Where a script tells of what it changes they do not
happen (`Exact`).

- `Rounds.Exact` (9 steps): a message that overtakes another leaves a client
  with something wrong until then.
- `Presence.Added` (6 steps): a server writes a member and dies before it sends
  `member_added`. A second connection of that user is not the first, so nobody
  is told that the user is there.
- `SQLFound.Told` (14): it dies in a leave, between the deletion and
  `member_removed`.
- `Presence.Accurate` (13): a user leaves on one server and joins on another at
  once, and `member_added` overtakes `member_removed`.
- `Presence.OnceRaw` (8): two frames `member_added` for one user. The server
  drops the second for the clients it has, so they hear one. Not when the user
  has left by then: a frame reaches the watcher at once in the model, and comes
  through the relay in truth. After `member_removed` it is news to the watchers.
- `Relay.Eviction`, `Relay.GapLimit` (11 each): over `_mostGaps` gaps the oldest
  is forgotten before its minute is over; and a gap that is split by a message
  found in it is not counted, so there can be more.
- `Unharmed` on a cluster: between the look at the heartbeat and the deletion a
  heartbeat can arrive. Clients hear `member_removed`, and `member_added` with
  that heartbeat (`Living` holds).

## The mutants

`mutants.sh` takes out one guard at a time. The first five are of the model as
it was first drawn: `fresh`, `last`, `silence` (in Redis `heartbeat`), `origin`
and `cursor`. The others are what was mended with it: `unchanged`, `name`,
`row`, `left`, `losses`, `memory`, `orphan`, `expiry`, `look`, `recheck`,
`lease`, `entry`, `retry`, `front`, `last look`, `mark`, `mute`, `all`,
`returning`, `order`, `key`, `list`, `again` and `told`; and all of `Reconcile`:
`touched`, `captured`, `same`, `alone`, `silent`, `own`, `wary`, `early`,
`ready` and `echo`.

## What it does not say

- Nothing about the isolates of one server that shares its list with no other.
  Their coordinator sends `member_added` and `member_removed` in the step that
  changes the list (`ChannelMembershipService`), so there a join cannot overtake
  a leave; `presence_order_test.dart` plays that.
- Nothing about servers of 1.32 beside these. They delete the members of a
  server they take for dead in two statements and leave its heartbeat; the
  tests play that.
- Clocks are taken to agree. In the code the database's heartbeat is written
  and judged by the clocks of the servers.
- Two processes that run at the same time with one name are not in it. The later
  one buries the earlier as it starts, which finds its heartbeat gone and puts
  its members back.
- A search that dies between taking a server off the list and looking again
  leaves that server off the list until its next heartbeat; on a cluster the
  same between taking a channel off and looking again, until the next join.
- A leave whose statement failed is made up for with the next heartbeat. In
  `Lease` that is a leave which waits before its steps, as any may; that a
  connection which subscribes again waits for it is for the tests.
- Who deletes the last rows of a user in SQL looks once more after its commit,
  and tells that the user is there when they joined elsewhere meanwhile
  (`_tellBack`). No step stands for that: a leave of theirs between the look and
  the message would be told first, as in `Rounds.Exact`, until the comparison.
  What it could not send it sends with the next heartbeat.
- Several members, channels or applications, and limits of members. That a
  server reads once for all its connections, spreads its channels over the
  period and asks for a hundred at most is for the tests; so is that it reads
  the members and the heartbeats one after the other.
- Redis keeps what it has acknowledged, but in `Losses` and `LossMends`. That a
  server puts its members back after Redis lost them is for the tests. It learns
  of it by its heartbeat; when one node of a cluster loses its data and another
  has the heartbeat, only as it compares a channel that a connection of its own
  is on.
