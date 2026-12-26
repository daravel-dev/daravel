# Checking the native core

What looks at the core beyond its tests and `fuzz/`. All of it is for those who
work on the core: neither the package nor an application needs any of it.

None of this makes the core "verified". Each tool says something about the
pieces named here, within the bounds named here, and nothing about the rest.

## Miri: undefined behaviour in what the tests run

```sh
cargo +nightly miri setup
MIRIFLAGS="-Zmiri-disable-isolation -Zmiri-permissive-provenance" \
  cargo +nightly miri test --lib
```

Checked with nightly-2026-12-23. The tests of `tests/session.rs` run under it
too, with sockets, when `-Zmiri-ignore-leaks` is added (a helper there leaks a
listener on purpose). Miri is some hundred times slower than the machine, and
the clock goes on meanwhile, so tests that count what comes within a time fail
there without a fault. Two can never pass, because the time is the core's own
(`LINGER` and `PARTING`): `a_crowd_of_floods_leaves_everybody_a_turn` and
`a_flood_after_the_close_is_cut_off`. The connections end before the test has
sent enough. We do not change the limits of the core for that.

The tests of `listener.rs` and those over Unix sockets are left out under Miri,
which has neither `SO_REUSEPORT` nor `AF_UNIX`.

## Kani: every input up to a bound

```sh
cargo install --locked kani-verifier --version 0.69.0 && cargo kani setup
cargo kani --lib
```

| Proof | For |
| --- | --- |
| `wire`: a read stays inside, numbers are read back | any offset and any length over 12 bytes |
| `ffi`: `slice`, `slice_mut` | any length a caller may give, over 16 bytes |
| `ffi`: `dn_alloc`, `dn_free` | any size up to 32, below 0 and near `isize::MAX` |
| `http1`: a step of the chunked decoder is that of RFC 9112, with our limits and without trailers | any state that can be reached, any byte: by induction, a body of any length that comes byte by byte |
| `http1`: a Content-Length is its digits | any 17 bytes |
| `json`: numbers | that all of 64 bits fit; that they are right for 16 bits |
| `json`: dates of MySQL | any 12 bytes |

Bodies that come in larger pieces are for the tests and `fuzz/`: Kani did not
finish with them.

The proofs assume what the caller of an `unsafe` function has to promise. The
calls that need a poll or a socket are not among them. What was too large for
Kani is run in full by a test instead: every text of two bytes, every day of
PostgreSQL, records of all sizes around the edge of the room there is.

## The model: every order of events

```sh
cd model
cargo run --release -- all 7 4    # scene, depth, threads
KQUEUE=1 cargo run --release -- all 7 4    # the same on the poll of macOS
./broken.sh                       # and that it finds what it is for
```

`model/` runs the loop as it is (`core.rs`, `http.rs`, `pipe.rs`, `batch.rs`,
`http1.rs`, `wire.rs`) on a small system of its own (`src/sim.rs`), with small
buffers, and goes through every order in which clients, servers, Dart and time
may act. After each step everything runs out, once with peers that read and
finish what they began, and once with peers that do nothing more. Then:

- every byte a peer sent has come to Dart, once, in order and under its own
  name, or that peer or Dart had ended it;
- every answer that Dart gave has gone out whole to a client that is there, also
  to one that closed its side;
- nothing comes for somebody before the word that it is open or after its end;
- nobody is cut before a time is over, and a client that does nothing more is
  gone once every time is;
- behind its last answer a client has two seconds in which it may still send: a
  connection that is closed sooner is reset by what comes, and the end of the
  answer is lost;
- a stop takes in who had connected, as far as there is room, and nobody who
  has left holds a place, also when there is no room to read who left;
- who has left is gone, and what Dart closed leaves within its deadlines;
- a peer on a Unix socket that closed is an end, and an error once Dart wrote
  what it did not take;
- what a peer that Dart connected to said last comes before the error that it is
  gone, also while Dart pauses;
- when Dart reads no more of a socket, it still hears that the peer is gone;
- when Dart has asked whether all is sent (`WRITTEN`) and nothing waits, it is
  told, not before and once; and a side that Dart ended ends for the peer, after
  what waited;
- each slot is free or used, once, and only who has one waits in the queue;
- whom the system gave to the core is open or has one end in the census that
  Dart reads when it stops, by the system's count and not the core's; and it is
  the one end that is right for that client (`Play::end`): by what it sent, how
  much of that Dart has, what it was told (whether its last answer is out to its
  end, by the answer's own lines, and says `connection: close`), whether it
  left, and what closed it. Also when Dart forces the end at any moment, with
  requests that wait for it, and when the poll does not take a socket or a call
  is interrupted;
- a call that fails again and again is not tried for ever, a stop in which each
  accept fails and takes long is over soon, and what waits for Dart is looked
  through at most once in a step, however many connections end in it;
- nothing is said of the connections of a server that has ended.

Some scenes are small enough to be run to the end. The others go to a depth.
`build.rs` lists the repairs that `broken.sh` takes out, and all are faults
that the core had, or would have without that line.

With `KQUEUE=1` the poll tells of what there is to read and of the room to
write in an event each, with the listener between the two, as a kqueue may, and
says that a side is closed also when the core has closed it itself. That
is from reading mio, the manual and the source of XNU, not seen on macOS.

Not in it: Windows, the rest of macOS, bodies in chunks, `100 Continue`, heads
that come in pieces and their time, a part of an answer that is neither the
first nor the last, the word that all of an answer is sent (`FLUSHED`), a socket
that Dart reads no more and whose own side it ends then, a body that stops
before Dart has heard of its request (`tests/session.rs` has that), the helper
thread (Loom, below), other failures of the system such as no more descriptors,
a TCP peer that closes both ways at once, a poll that tells of room only when
there is a good part of it, and more events in one poll in another order than
they came. The flags of its poll are those we saw on Linux 6.8.

## Loom: the two threads of `ffi.rs`

```sh
RUSTFLAGS="--cfg loom" cargo test --release --locked --lib idle -- --nocapture --test-threads 4
./loom/broken.sh                  # and that it finds what it is for
```

`Link` in `ffi.rs` is the one place where the core has two threads. While Dart
is idle, a helper thread watches the poll in its place. The promise, once
`dn_turn` has answered 0 (Dart is armed) or `dn_close` was called:

- when an event comes, or the deadline that Dart armed with is over, or was over
  before, the helper posts to Dart's port. When the close comes, or the port is
  gone, it ends. It takes a bounded number of its own steps for that: no wake
  is lost, and it does not go round without end;
- it posts at most once for an arm (seen to within one post, where a post for the
  arm before may still be under way). A post may come though there is nothing any
  more, and Dart then takes a turn for nothing;
- no post begins after `dn_close` has returned, and none is still under way;
- the core is freed once, by whoever of the two leaves last, and nobody waits
  on its poll after that.

[Loom](https://docs.rs/loom) runs the scenes of `loom/scenes.rs` in every order
of the threads, up to a number of switches, and with the older values that a
weakly ordered atomic may still give, as far as Loom models them. What runs is
`ffi.rs` as it is, from `dn_open` to `dn_close`. `src/sync.rs` gives it the
locks, atomics and threads of `std`, or with `--cfg loom` those of Loom and the
small system of `loom/system.rs`: a poll, its waker, a clock and a core without
connections. A post that never comes, or a helper that never ends, is a
deadlock there. Loom 0.7.3 is a dev dependency under that flag only. No library
and no other test is built with it.

The scenes: an event before, while and after Dart arms; two events; a deadline,
also one that is over already; a shorter deadline while the helper waits for a
later one or for ever; a wake that Dart took itself; two arms; a close before
any turn, after one arm and after two, beside an event or a deadline; an isolate
that is gone, before and after the helper finds out.

The bound is how often Loom may stop a thread that could go on, within one
order; where a thread waits, others run without being counted. Four threads of a
development server took

| `LOOM_MAX_PREEMPTIONS` | Orders, all scenes | Time |
| --- | --- | --- |
| 4 (as above) | 1,290,000 | 70 seconds |
| 5 | 8,760,000 | 8 minutes, with other work beside it |

With 255, which is no bound, three small scenes run to their end within seconds:
the helper that has left, the deadline that is over, and the close before any
turn. An event alone had not after 100 seconds.

`loom/broken.sh` puts thirteen faults into a copy of `ffi.rs`, one at a time,
and Loom has to find each: no `notify_one`, `asleep` set after the wait, no
wake for a shorter deadline, `polls` or `armed` set too late, an arm that is
not taken, `closed` not looked at after the wait, a close that does not wait
for a post, is not told of its end, or cannot know of it yet, no arm at the
close, `closed` set after it, and a `Link` that the close keeps. It looks for
them with two switches, in a minute or two; with the beginning of a name it
tries those only. Two kinds of change are no faults, and it has to find nothing
(five runs, three switches):

- `Relaxed` for every access to `armed`, to `closed`, or to both. All that one
  thread has to learn from the other goes through the lock `parked`, which puts
  it in order. Dart sets both under it or before it, and the helper decides
  under it. The one look at `closed` outside may miss a close; the arm of the
  close then wakes the wait that follows. We keep the stricter orders, which are
  right without this argument;
- `armed.swap(false)` as a load and a store, also with a turn of Dart between
  them. The helper alone takes an arm, and whenever it does, it posts. A post
  for the arm before serves the one after it as well.

What this does not cover:

- Windows, which has another `ready` (to be written with the port), and macOS,
  where the poll is a kqueue. The stand-in follows epoll as the helper sees it:
  what lies in the poll can be seen until a turn takes it, also when it came
  before the wait;
- the order of memory between threads that only a call of the system gives. The
  stand-in has a lock around each, as kernels do in practice;
- failures of the system (`poll` or the waker with an error, no thread), a wait
  cut into pieces of 60 seconds, a condition variable that wakes for nothing,
  time that passes between reading the clock and waiting, and a turn that
  itself waits;
- what the real core does in a turn (the model, above), and Dart's own side:
  that it takes a turn for each post and calls nothing after the close;
- more switches, more events and more arms than the scenes have.

Loom 0.7.3 also has a gap that made it report a deadlock no machine can have: a
store behind the value that a swap read is not taken to be behind the swap.
`AtomicBool` in `loom/system.rs` says how we go around it, and what that hides.

## Tried and not used: Anneal

`cargo-anneal` 0.2.0-alpha.19 checks proofs in Lean about Rust functions. We
proved two small functions written for the trial, which are not in the core: a
number rounded up to a multiple of 8, and a chunk size with one more figure and
its limit. The core has the same arithmetic in lines of its own, so these
proofs say nothing about the core. This version takes only functions on
numbers, without pointers, and by its own words it is experimental and leaves
open whether the built library matches the source. Kani proves the chunk size
on the core's own lines, and a test covers the rounding. It would be worth
another look once it can take the core's own functions, those with pointers
above all.
