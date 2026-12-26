# Broadcasting servers, as a model

Four small TLA+ models of what several broadcasting servers do with one
database or one Redis:

- `Lease.tla`: the heartbeat of a server and what it is for. Server A has one
  presence member, who may subscribe a second time; it may stall, die and start
  again under its name, while two others take it for dead and the user's other
  connection leaves a third. `Store` is `SQL`, `Redis` or `Cluster` (a Redis
  Cluster, where no script sees the channel and the heartbeat together).
- `Listing.tla`: Redis only. A channel is taken off the list of channels while
  another server joins it.
- `Presence.tla`: two connections of one user on two servers that live, and who
  hears `member_added` and `member_removed`.
- `Relay.tla`: the database relay. Writers commit their ids in any order, one
  server reads them, another prunes.

Every step is one SQL statement, one transaction, one Redis command or one
script of the code, and names the function it stands for. TLC tries every order
of those steps, within the bounds below.

It is a drawing of the code, made by hand. What TLC says holds for the drawing,
within the bounds. Whoever changes one of the functions it names changes the
model as well. That the code does what is drawn is for the tests, which play
the traces against real stores: `cluster_races_test.dart` in daravel and
`broadcasting_races_test.dart` in daravel_redis.

`stamps.txt` names the code of each step, with a hash of it. When that code
changes, `dart run tool/models.dart --check` (CI) is red and names the step:
look whether it still does what the code does, change the model if not, run
`./check.sh`, then `--stamp=broadcasting`. A function that a listed one calls
has a line of its own: a new one needs it too. A stamp says that somebody
looked, not that the two agree. (`test_models/pool` in daravel is of the other
kind: it runs the code itself.)

## Running it

```sh
./check.sh                  # all ten configurations, beside each other
./check.sh Relay            # one of them
./check.sh Relay.Eviction   # one property, with a shortest trace if broken
./mutants.sh                # each guard is taken out once and must be missed
```

Java 11 or later is needed. `TLA2TOOLS` names a `tla2tools.jar` you have;
without it `check.sh` loads release v1.7.4 once into the user's cache. Either
way its checksum must be a known one. `TLC_WORKERS` (4), `TLC_HEAP` (2g, for
each configuration) and `TLC_TIMEOUT` (465s) can be set.
`.github/workflows/models.yml` runs both scripts every week, and for a pull
request that changes a file here; no test suite does.

## Bounds, states

| Configuration | Bound | Distinct states |
| --- | --- | --- |
| `SQL` | one member, two others, two heartbeats after the first | 204,255 |
| `Redis` | the same | 512,093 |
| `Cluster` | the same | 864,370 |
| `SQLFound` | the same, one heartbeat | 25,698 |
| `RedisFound` | the same, one heartbeat | 73,056 |
| `ClusterFound` | the same, one heartbeat | 113,492 |
| `Listing` | one that joins, one that leaves, one server | 7 |
| `ListingCluster` | the same, on a cluster | 26 |
| `Presence` | two connections of one user, one lost reply | 1,115 |
| `Relay` | two ids while time passes; up to six at one moment, two gaps | 29,967 |

`check.sh`: 28 s on 4 cores. `mutants.sh`: 29 mutants, 22 s.

Time in `Lease` goes by in ticks of ten seconds. In Redis a command arrives in
the tick it is sent in, and no tick passes between taking a server off the list
and looking at its key again. In `Relay` a read takes about a second, and the
reader never stalls for a minute.

## What holds, within those bounds

- `Unharmed` (`SQL`, `Redis`): nobody is told that the members of a server left
  that was not silent as they were deleted.
- `Living`: a server that has said that it lives has its members, and the
  clients of the others show them, also when it was silent and taken for dead.
  Those who were told that the user left because that server did not count hear
  that they are there with the heartbeat after.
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

## What we do not promise

TLC gives a trace for each.

- `Presence.Added` (6 steps): a server writes a member and dies before it sends
  `member_added`. A second connection of that user is not the first, so nobody
  is told that the user is there.
- `SQLFound.Told` (16): it dies in a leave, between the deletion and
  `member_removed`. The watchers show the user until they subscribe again.
- `Presence.Accurate` (13): a user leaves on one server and joins on another at
  once, and `member_added` overtakes `member_removed`.
- `Presence.OnceRaw` (8): two frames `member_added` for one user. The server
  drops the second for the clients it has, so they hear one. Not when the user
  has left by then: a frame reaches the watcher at once in the model, and comes
  through the relay in truth. After `member_removed` it is news to the watchers,
  who show the user until they subscribe again.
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
`returning` and `order`.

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
- Several members, channels or applications, and limits of members.
- Redis keeps what it has acknowledged. That a server puts its members back
  after Redis lost them is for the tests. It learns of it by its heartbeat: when
  one node of a cluster loses its data and another has the heartbeat, it does
  not.
