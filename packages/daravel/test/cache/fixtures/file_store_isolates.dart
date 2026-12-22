import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';

/// What [workers] isolates of this process counted together, each with a
/// `FileStore` of its own on [directory] and no coordinator, as a queue
/// worker or an `Isolate.run` has none.
typedef Tally = ({
  int increments,
  int added,
  int forgotten,
  int locked,
  int allowed,
});

/// Keys that every isolate adds, forgets and locks once.
const int contestedKeys = 40;

/// Attempts of each isolate at the limit of [rateLimit].
const int attempts = 60;
const int rateLimit = 50;

/// Increments of each isolate, with a `touch` beside each.
const int increments = 100;

Future<Tally> exercise(String directory, int workers) async {
  final results = await Future.wait([
    for (var i = 0; i < workers; i++)
      Isolate.run(() => _worker(directory, 'w${pid}_$i')),
  ]);
  return results.reduce(add);
}

Tally add(Tally a, Tally b) => (
  increments: a.increments + b.increments,
  added: a.added + b.added,
  forgotten: a.forgotten + b.forgotten,
  locked: a.locked + b.locked,
  allowed: a.allowed + b.allowed,
);

Future<Tally> _worker(String directory, String owner) async {
  final store = FileStore(directory);
  final limiter = CacheRateLimitStore(() => store, failClosed: true);
  const ttl = Duration(minutes: 5);

  final counted = await Future.wait([
    for (var i = 0; i < increments; i++) ...[
      store.increment('counter').then((_) => true),
      store.touch('counter', ttl).then((_) => false),
    ],
  ]);
  Future<int> winners(Future<bool> Function(int key) take) async =>
      [for (var i = 0; i < contestedKeys; i++) await take(i)]
          .where((won) => won)
          .length;
  final added = await winners((i) => store.add('once$i', owner, ttl: ttl));
  final forgotten = await winners((i) => store.forget('there$i'));
  final locked = await winners((i) => store.acquireLock('l$i', owner, ttl));
  final passed = await Future.wait([
    for (var i = 0; i < attempts; i++) limiter.attempt('login', rateLimit, ttl),
  ]);
  return (
    increments: counted.where((one) => one).length,
    added: added,
    forgotten: forgotten,
    locked: locked,
    allowed: passed.where((result) => result.allowed).length,
  );
}

/// One of the processes of `file_store_isolates_test.dart`: prints its
/// [Tally] as five numbers. With `hold` it takes the OS lock of a file as
/// the versions before 1.30 did, says so, and keeps it until it is killed.
Future<void> main(List<String> args) async {
  if (args.first == 'hold') {
    final handle = await File(args[1]).open(mode: FileMode.append);
    await handle.lock();
    stdout.writeln('held');
    await stdout.flush();
    await Future<void>.delayed(const Duration(minutes: 5));
    await handle.close();
    return;
  }
  final tally = await exercise(args[0], int.parse(args[1]));
  stdout.writeln(
    '${tally.increments} ${tally.added} ${tally.forgotten} '
    '${tally.locked} ${tally.allowed}',
  );
}
