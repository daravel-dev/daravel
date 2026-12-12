# Media library baseline (Blueprint #175, M0)

The uploads and image conversions of `daravel_medialibrary` 1.28.1 as they
are before any change to the library: one 24 MP JPEG with three
conversions, eight at once, a 64 MiB file, a page of models with their
media URLs, the stages of one conversion, and libvips as an external
reference. One machine, one day: these numbers are for deciding what to
change in the library, not general claims.

```text
date:     2026-12-12 (Dart scenarios 15:33–15:55 UTC, libvips 15:55–16:00 UTC,
          C1 16:10–16:11 UTC)
commit:   fd887ebf (origin/main) plus this bench
daravel:  1.28.1
machine:  x86-64 Linux server shared with other workloads, with more cores than any run used
load:     7.02 8.32 5.05 before the Dart scenarios, 4.95 4.89 5.14 after the libvips runs;
          1.22 2.59 3.94 before C1, 2.17 2.68 3.93 after
dart:     3.14.2 (stable), AOT (dart build cli)
image:    package:image 4.13.1
libvips:  8.14.1 (Debian 12 bookworm-slim, libvips-tools), only in scenario F
```

[environment.txt](environment.txt) has the settings and the inputs'
checksums; [raw/](raw/) has one JSON line per Dart process, the output of
every libvips configuration and `report.md`, which `report` printed from
them. Machine identifiers were removed: the one raw value that held one,
the CPU count `nproc` printed in `raw/vips-environment.txt`, reads
`redacted`. `bench/vips/run.sh` was changed after this run so that it no
longer prints the count, only whether it is the host's.

## What was run

`bench/bin/medialibrary_bench.dart` through the library's own API: a model
`Post` with three conversions, all `nonQueued()`,
`fit(Fit.crop, 300, 200)` (`thumb`), `width(800)` and `width(1600)`; the
file handed over as `UploadedFile.temporary`, as the multipart parser
hands an upload over; SQLite and the `public` local disk in a temporary
directory. The 24 MP JPEG (6000 × 4000, 10.6 MB) is generated the same way
every time: gradients, soft shapes, a fine pattern and grain, at quality
90, so it compresses as a photo does. `MEDIA_MAX_FILE_SIZE` is raised to
128 MiB, since the default of 10 MiB refuses both inputs; the other
settings are the defaults, so `MEDIA_MAX_CONCURRENT_CONVERSIONS` is 2 and
`Concurrency` has at most 4 workers (`min(CPUs, 4)`).

Every scenario ran in 3 processes of its own, one after the other, with
20 s between them, so the peak RSS (`ProcessInfo.maxRss`, the high-water
mark of the whole process, every isolate of it included) is that
scenario's alone. Each process ran one iteration first that is not
counted (20 for D; none for C1). The median and p99 are by nearest rank
(for an even count the median is the lower of the two middle values), so
of A's 60 latencies and B's 96 the p99 is the highest one. The Dart
processes ran without a CPU quota, so the VM's own threads (the garbage
collector's helpers, for one) could use other cores; if anything that
favours Dart against F, whose containers had one.

```bash
cd bench
dart build cli -t bin/medialibrary_bench.dart -o build/medialibrary_bench
B=build/medialibrary_bench/bundle/bin/medialibrary_bench
$B generate --out=build/media-input
$B all --input=build/media-input --out=results/2026-12-12-medialibrary/raw \
  --work=<temporary directory> --processes=3 --pause=20
# C1 was run afterwards on its own (all runs it with the others):
$B all --only=C1 --input=build/media-input --out=results/2026-12-12-medialibrary/raw \
  --work=<temporary directory> --processes=3 --pause=10
RUNS=20 BATCH_RUNS=5 PAUSE=15 bash vips/run.sh build/media-input results/2026-12-12-medialibrary/raw
$B report --raw=results/2026-12-12-medialibrary/raw
```

## Uploads (A to D)

Latency is the time of `toMediaCollection` (for D, of the page and its 20
URLs), with the conversions included, as they are not queued. Throughput
is, for A, C, C1 and D, the count divided by the sum of the latencies, so
it leaves out creating the models before and deleting the media after
each iteration; for B and B4 it is the uploads divided by the sum of the
batches' times.

| Scenario | Processes × iterations | Median | p99 | Throughput | RSS after boot | Peak RSS | Queries |
| :-- | --: | --: | --: | --: | --: | --: | --: |
| A: one 24 MP JPEG, three conversions | 3 × 20 | 4 309 ms | 4 740 ms | 0.23 uploads/s | 15 MiB | 223–225 MiB | 4 per upload |
| B: eight at once, 2 conversions at a time | 3 × 4 batches | 14 356 ms | 17 904 ms | 0.45 uploads/s (batch of 8: median 17 758 ms) | 14–15 MiB | 507–602 MiB | 4 per upload |
| B4: the same, `MEDIA_MAX_CONCURRENT_CONVERSIONS=4` | 3 × 4 batches | 7 533 ms | 9 343 ms | 0.87 uploads/s (batch of 8: median 9 169 ms) | 14–15 MiB | 702–733 MiB | 4 per upload |
| C: 64 MiB, not an image, 21 uploads per process | 3 × 20 | 297 ms | 339 ms | 3.40 uploads/s | 15 MiB | 256–257 MiB (high-water of 21 uploads) | 3 per upload |
| C1: the same, one upload per process | 3 × 1 | 238 ms | 257 ms | 4.13 uploads/s | 15 MiB | 174–175 MiB | 3 per upload |
| D: a page of 20 models, `getFirstMediaUrl('cover', 'thumb')` each | 3 × 200 | 1.04 ms | 1.65 ms | 929 pages/s | 49–50 MiB | 48 MiB | 22 per page |

Peak RSS is the range over the three processes. B's latencies ran from
12.3 s to 17.9 s, B4's from 7.1 s to 9.3 s. In D the RSS after boot is read
after the 100 models were seeded, from `/proc` (`currentRss`), while the
peak comes from `getrusage`, and the first is 1.1–1.5 MiB the higher.
C's peak is the high-water mark of a process that made 21 uploads one
after the other, buffers the collector had not freed yet included; C1,
one upload in a fresh process, is the peak of a single upload.

## Where a conversion's time goes (E)

`package:image` called as `convertImageSync` calls it, on the process's
main isolate (the library runs it on a `Concurrency` worker): a
`JpegDecoder` held to `MEDIA_MAX_IMAGE_PIXELS`, `copyResize` with
`Interpolation.cubic` to the size the library computes, `encodeJpg` at
quality 75; then `convertImageSync` itself on the same conversion, as the
check that the stages add up. 3 processes × 10 iterations, medians:

| Conversion | decode | resize | encode | sum | `convertImageSync` | decode share |
| :-- | --: | --: | --: | --: | --: | --: |
| `thumb` (300 × 200) | 1 180 ms | 13 ms | 3.2 ms | 1 196 ms | 1 236 ms | 99 % |
| `w800` (800 × 533) | 1 179 ms | 99 ms | 21 ms | 1 299 ms | 1 330 ms | 91 % |
| `w1600` (1600 × 1067) | 1 180 ms | 357 ms | 86 ms | 1 623 ms | 1 658 ms | 73 % |
| the set of three | 3 538 ms | 469 ms | 110 ms | 4 118 ms | 4 224 ms | 86 % |

The original is decoded **3 times per set of three conversions**, once per
conversion: `MediaLibrary._generate` reads the original once, then calls
`convertImage` for each conversion, and each call decodes it again on a
worker (`convertImageSync`). Peak RSS of these processes: 175–179 MiB.

## libvips, an external reference (F)

Not Daravel and no FFI: libvips 8.14.1's command-line tools in a container
(`bench/vips/`), on the same JPEG, making the same three outputs at quality
75. Every set starts **three `vips` processes**, and their start is in the
time: `vips --version` alone takes a median of 45 ms (p99 51 ms), so about
135 ms of each set. `--cpus` sets a CPU quota; libvips's default
concurrency follows the CPUs a process may run on, which the quota does
not change: it starts one thread per CPU the container sees (all of the
host's), so "default" below is that many threads under the quota.
The peak RSS is of one `vips` process, measured with `/usr/bin/time`, not
of a run: two or four ran at once in the batches.

| Configuration | Runs | Median | p99 | Peak RSS of one process |
| :-- | --: | --: | --: | --: |
| one set, `vipsthumbnail`, `--cpus=1`, `VIPS_CONCURRENCY=1` | 20 | 700 ms | 706 ms | 55 MiB |
| one set, `vipsthumbnail`, `--cpus=1`, default concurrency | 20 | 1 420 ms | 1 509 ms | 195 MiB |
| one set, `vips resize`, `--cpus=1`, `VIPS_CONCURRENCY=1` | 20 | 919 ms | 939 ms | 62 MiB |
| one set, `vips resize`, `--cpus=1`, default concurrency | 20 | 1 643 ms | 1 723 ms | 214 MiB |
| 8 sets, 2 at a time, `vipsthumbnail`, `--cpus=2`, `VIPS_CONCURRENCY=1` | 5 | 2 791 ms | 2 815 ms | 55 MiB |
| 8 sets, 2 at a time, `vipsthumbnail`, `--cpus=2`, default concurrency | 5 | 5 442 ms | 5 570 ms | 223 MiB |
| 8 sets, 4 at a time, `vipsthumbnail`, `--cpus=4`, `VIPS_CONCURRENCY=1` | 5 | 1 401 ms | 1 414 ms | 55 MiB |

`vipsthumbnail` shrinks the JPEG while decoding it (shrink-on-load);
`vips resize` decodes every pixel first, as `package:image` does. The
one-set rows on one CPU compare with A, where one conversion runs at a
time on one worker isolate, and E, which runs them one at a time on the
main isolate; the 8-set rows with B (two at a time, two CPUs) and B4
(four, four). The Dart runs had no CPU quota (see above). The outputs
have the same sizes (checked with `vipsheader`); their image quality was
not compared.

## What the numbers say

- **Decoding dominates.** Of the 4.1 s the three conversions take, 3.5 s
  (86 %) is decoding the same 24 MP JPEG three times, 1.18 s each; resizing
  is 0.47 s and encoding 0.11 s. Decoding once and resizing each variant
  from that image would take, by adding E's medians, about 1.18 + 0.47 +
  0.11 = 1.76 s instead of the stages' 4.12 s (about 1.9 s against
  4.22 s with `convertImageSync`'s 0.1 s added). That is arithmetic on measured stages,
  not a measurement of such a change. `convertImageSync` takes about 0.1 s
  per set more than its stages (the checks before decoding, the plan of
  sizes and the rest; the bench does not split it).
  The thumbnail's resize takes 13 ms for 24 MP, which suggests `copyResize`
  reads a few neighbours per output pixel rather than every source pixel;
  that is a matter of image quality this bench does not measure.
- **A** is almost all conversion: 4.31 s against 4.22 s for
  `convertImageSync` alone (in other processes), so storing the original,
  the 4 queries and the copies to the worker take about 0.1 s. Peak RSS 223–225 MiB against
  15 MiB after boot.
- **B** shows the concurrency limit. 24 conversions at 2 at a time take
  17.8 s, about 12 conversions one after another; throughput is twice A's
  (0.45 against 0.23 uploads/s). No upload finishes early: each upload
  waits for its conversions one by one, each at the back of the queue,
  so the eight move forward together and even the fastest took 12.3 s.
  With 4 at a time (B4) the batch takes 9.2 s and throughput is 3.8 times
  A's, so the conversions scale across the 4 worker isolates. Peak RSS
  rises with the conversions in flight: 507–602 MiB at 2, 702–733 MiB
  at 4, with a spread of almost 100 MiB between processes at 2. The
  isolates share one heap, so these are the process's numbers.
- **C buffers the whole file.** One 64 MiB upload that is not an image,
  in a fresh process (C1), peaks at 174–175 MiB, about 160 MiB over the
  15 MiB after boot, 2.5 times the file. After 21 uploads in one process
  (C) the high-water mark is 256 MiB, as buffers of earlier uploads wait
  for the collector. The code reads the upload into memory (`FileAdder`
  takes `UploadedFile.bytes()`, a `File.readAsBytes`) and writes it with
  `LocalDisk.put`, a `File.writeAsBytes` of those bytes; the bench does
  not split the 160 MiB between those steps.
- **D is N+1.** A page of 20 runs 22 queries: the count, the page, and one
  `media` query per model, from `getFirstMediaUrl` (through `getMedia`). On
  SQLite in the same process the page takes 1.04 ms; on a database across
  a network each of the 20 queries adds a round trip.
- **libvips is several times faster, with less memory per process.** One
  set on one CPU with `VIPS_CONCURRENCY=1` takes 0.70 s with shrink-on-load
  and 0.92 s without, three process starts included, against 4.2 s for the
  same work in `convertImageSync` (E) and 4.3 s for upload A: about 6 times
  faster with shrink-on-load and 4.6 times with a full decode. The 8-set
  batches take 2.8 s on two CPUs and 1.4 s on four, against B's 17.8 s and
  B4's 9.2 s, about 6.4 and 6.5 times. A `vips` process peaks at
  55–62 MiB; the Dart process of A, the whole application with its
  isolates, at 223 MiB, so the two RSS numbers are not of the same thing.
  libvips's default concurrency under a one- or two-CPU quota was slower
  (1.4 s, 5.4 s) and used 3–4 times the memory, likely because its
  threads, one per CPU the container sees (all of the host's), compete
  for the quota; that says how not to run libvips in a
  small container, not how fast it is on free cores, which this bench did
  not measure. Through FFI there would be no process start; how much of
  the difference an engine in the library would keep is for the PR that
  builds it to measure.
