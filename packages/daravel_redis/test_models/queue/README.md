# The Redis queue, as a model

`Queue.tla` is a TLA+ model of one job on the Redis queue: two workers, a
supervisor, `queue:retry` and the `failed_jobs` table. Every step of it is one
Redis script, one SQL statement or one transaction of the code, and names the
function it stands for. TLC tries every order of those steps, crashes
included, within the bounds of the `.cfg` files.

```sh
./check.sh Control   # every state: the guards of the scripts hold
./check.sh NoLoss    # one property, with a shortest trace when it is broken
./mutants.sh         # each guard taken out of a script must be missed
```

It needs Java 11 or later. `TLA2TOOLS` names a `tla2tools.jar` you have;
without it `check.sh` loads a pinned release and checks its checksum.

Against the present code the control passes (743,545 states, 122,428 of them
distinct) and these properties are broken, each by a trace of the length given:
OwnerRecords (5), SingleSuccess (8), ConsistentOutcome and OwnReport (10),
SingleWinner, OwnerDeletes, OwnerReleases and OwnerExtends (12), NoLoss and
RetryAtMostOnce (13), RetryAtLeastOnce and SingleFailure (16); NoLoss without
any retry (`OnlyWorkers`) in 18.
