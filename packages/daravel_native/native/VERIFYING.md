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

The tests of `listener.rs` are left out under Miri, which has no
`SO_REUSEPORT`.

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
- a stop takes in who had connected, as far as there is room;
- who has left is gone, and what Dart closed leaves within its deadlines;
- each slot is free or used, once, and only who has one waits in the queue.

Some scenes are small enough to be run to the end. The others go to a depth.
`build.rs` lists the repairs that `broken.sh` takes out, and all are faults
that the core had, or would have without that line.

Not in it: Windows and macOS, bodies in chunks, `100 Continue`, heads
that come in pieces and their time, a part of an answer that is neither the
first nor the last, the word that all is sent (`FLUSHED`), a socket that Dart
shuts on one side or pauses for good, the helper thread, failures of the
system such as no more descriptors, and more events in one poll in another
order than they came. The flags of its poll are those we saw on Linux 6.8.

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
