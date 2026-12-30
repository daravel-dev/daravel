# One job on the database queue

Run `bash check.sh`, `bash check.sh Live` and `bash mutants.sh` here.
The scripts use Java and the checked jar in `TLA2TOOLS` or `TLA2TOOLS_JAR`,
or fetch v1.7.4. Four workers, seed 21, 175 seconds per check.
`TLC_FP` (27) says with which of its 131 functions TLC makes a fingerprint of a
state. With a fixed one, two states that it takes for one are one in every run:
give another now and then.
After a change to a declaration in `stamps.txt`, compare the steps below
with the code again and run the checks before renewing the stamps from the
workspace with `dart run tool/models.dart --stamp=sql_queue`.
The hashes track token changes. They cannot check that the model is faithful.

## Steps and bounds

Two workers, one row with a new id, two tries, four reservations in
Control (3,459 distinct states), three in Live (2,367). Workers can die
between steps and their slots can be reused. A handler can be slow.

* Read saves the attempts and the kind of row that DatabaseQueue.pop
  selected. Claim compares those attempts and the reservation or due
  condition again in the UPDATE. Deadline stands for crossing a whole
  second at which the row is due or stale. Extend after a stale read
  changes reserved_at, so the old snapshot becomes obsolete.
* Begin is the check before the handler, with prompt starts or a renewed
  reservation. An attempt after the second goes straight to failure.
  Return covers success, release and permanent failure. Timeout retries
  once, then fails. Release checks attempts and a non-null reservation.
  What listens to the error of an attempt belongs to its run: Extend can
  come until the end of the attempt is decided.
* Finish commits a successful delete, or a failure record and delete
  together. The unique lock, when present, belongs to the same database
  and has an owner. On success the lock goes first, on failure it goes
  last. A refused removal rolls back the writes. Crash before commit
  has the same durable effect as death before the whole step.
  TakeOver models another dispatch acquiring the expired lock.
* Together compares the resolved connection names. Comparing the raw
  names instead enables Record. Read, Claim, Begin, Return (failure),
  Record then breaks FailureAtomic. The regression in
  `test/queue/database_queue_rq2_test.dart` holds the job with a foreign
  key so the database refuses the DELETE.

## Checks

NoLoss requires a queued job, completion or a failure record. FailureAtomic
forbids a committed failure alongside a live job. OneLease checks for a
second claim before expiry and a stale release or removal. OwnerOnly checks
that the original lock is gone at completion, is returned at most once
and a later owner keeps its lock. The mutant deletes by key alone.
Ends requires eventual removal with fair polling, work and deadlines,
once crashes cease, excluding tails needing more reservations.

This covers committed SQL, a common clock, an unblocked poll and timely
extension writes. It leaves out errors in the lock store, the fallback to
separate writes, legacy payloads, external reclaim, retries by command,
attempt saturation at 255, the effects of an abandoned handler and delayed
replies. It makes no claim of single execution past expiry. The batch
repository prunes records only. There is no batch or chain dispatch here.
