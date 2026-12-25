@Tags(['integration'])
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';
import 'dart:math';

import 'package:test/test.dart';

import 'support/kept_twins.dart';

/// The same random steps on two applications, one that keeps its prepared
/// statements on the server and one with `DB_STATEMENT_CACHE_SIZE=0`, each on a
/// database of its own: every answer, every SQLSTATE and at the end every table
/// must be the same (`support/kept_twins.dart`). Left out is only what the
/// guide says a kept statement does not see at once, "What a connection keeps",
/// and the one transaction of an isolate that fails after a type has changed:
/// that one runs again.
///
/// Runs when `DARAVEL_TEST_PG` is set, with the same few seeds each time: a new
/// one could meet an exception of the guide that the test does not know, in a
/// change that has nothing to do with it. `DARAVEL_KEPT_SECONDS` runs others for
/// that long, `DARAVEL_KEPT_SEED` is the first of them, else one at random.
void main() {
  final environment = Platform.environment;
  final url = environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test(
      'kept statements (skipped: DARAVEL_TEST_PG not set)',
      () {},
      skip: true,
    );
    return;
  }
  final seconds = int.tryParse(environment['DARAVEL_KEPT_SECONDS'] ?? '') ?? 0;
  final first = int.tryParse(environment['DARAVEL_KEPT_SEED'] ?? '');
  final from = first ?? (seconds > 0 ? Random().nextInt(1 << 30) : 1);

  late String keptUrl;
  late String freshUrl;
  setUpAll(() async => (keptUrl, freshUrl) = await twinDatabases(url));

  for (final (i, (pool, reads, settings)) in <(int, int, List<String>)>[
    (1, 0, []),
    (1, 8, []),
    (2, 8, ["DateStyle = 'SQL, DMY'", "TimeZone = 'Asia/Makassar'"]),
    (2, 0, ["IntervalStyle = 'iso_8601'", 'extra_float_digits = 0']),
  ].indexed) {
    test(
      'A kept statement answers as a new one: pool $pool, shared reads $reads, '
      '$settings',
      () async {
        final twins = Twins(
          Lane(keptUrl, keeps: true, pool: pool, sharedReads: reads),
          Lane(freshUrl, keeps: false, pool: pool, sharedReads: reads),
          settings,
        );
        addTearDown(twins.close);
        final tally = Tally();
        final watch = Stopwatch()..start();
        final faults = <String>[];
        for (
          var seed = from + i;
          seconds == 0
              ? tally.seeds < 6
              : watch.elapsed.inSeconds < seconds && faults.length < 5;
          seed += 4
        ) {
          final (tables, steps, found) = await walk(twins, seed, 60, tally);
          if (found == null) {
            continue;
          }
          if (found.exception case final name?) {
            tally.exceptions[name] = (tally.exceptions[name] ?? 0) + 1;
            continue;
          }
          final (fewest, last) = await shrunk(twins, tables, steps, found);
          faults.add(
            'DARAVEL_KEPT_SEED=$seed\n${tables.take(2).join('\n')}\n'
            '${fewest.join('\n')}\n=> $last',
          );
          if (seconds == 0) {
            break;
          }
        }
        tally.stale = twins.kept.staleTransactions;
        printOnFailure('$tally');
        if (seconds > 0) {
          print('$tally');
        }
        expect(faults, isEmpty, reason: faults.join('\n\n'));
        if (pool == 1) {
          expect(tally.runsByName, greaterThan(50), reason: '$tally');
        }
      },
      timeout: seconds == 0
          ? null
          : Timeout(Duration(seconds: seconds * 2 + 300)),
    );
  }
}
