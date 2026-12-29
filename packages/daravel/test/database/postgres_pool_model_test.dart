// The model of test_models/pool on PgWirePool as it is, and with faults put in.
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../test_models/pool/make.dart';

/// The scene that finds each fault, and what it says of it.
const Map<String, (String, String)> finds = {
  'lost-waiter': ('ones', '1 wait while there is a connection or a place'),
  'two-owners': ('ones', 'connection 0 is free and in use'),
  'count-after-connect': ('ones', '1 places are taken by 0 connections'),
  'endless-close': ('closing', 'a close with force waits for those at work'),
  'close-forgets-readers': ('shared-closing', 'still waits after every'),
  'place-after-close': ('turns', '2 places are taken by 1 connections'),
  'locks-stay': ('ones', 'as another left it'),
  'spent-goes-on': ('ones', 'as another left it'),
  'one-alarm': ('one-line', 'still waits after every deadline'),
  'not-quiet': ('reads', 'Reads are on their way.'),
  'reads-not-filled': ('reads', 'a read waits while there is room for it'),
  'joins-cancelled': ('reads', 'one turn never ends'),
  'second-close': ('closing', 'a close with force waits for those at work'),
  'dead-one': ('one-line', 'and is closed'),
  'slow-is-kept': ('one-slow', '0 of 1 lines that move are kept for them'),
  'slow-counts': ('one-slow', '0 of 1 lines that move are kept for them'),
  'room-kept-empty': ('many-reads', 'a read waits while there is room for it'),
  'kept-for-nobody': ('one-line', 'a line is kept for nobody'),
  'new-line-unseen': ('one-slow', '0 of 1 lines that move are kept for them'),
  'refused-counts': ('full', 'places are taken by'),
  'refused-has-room': ('full', 'wait while there is a connection or a place'),
  'grows-for-the-next': ('full', 'wait while there is a connection or a place'),
  'asks-no-more': ('full', 'wait, and nobody asks the server again'),
  'leaver-stays': ('leavers', 'one that waits no more stands in the queue'),
  'leaver-keeps': ('leavers-turns', '1 places are taken by 0 connections'),
  'late-is-lost': ('leavers', 'close() never ends'),
  'waits-for-a-leaver': (
    'leavers-full',
    'one that waits no more stands in the queue',
  ),
  'promised-to-nobody': ('one-line', '1 places are promised to 0 callers'),
  'promise-stays': ('one-line', '1 places are promised to 0 callers'),
};

void main() {
  late final Directory built;

  setUpAll(() => built = Directory.systemTemp.createTempSync('pool_model'));
  tearDownAll(() => built.deleteSync(recursive: true));

  /// What the model says of the pool, without the line of [fault], for every
  /// order of so many [events] in [scene].
  Future<ProcessResult> run(String scene, int events, {String? fault}) {
    final to = p.join(built.path, fault ?? 'as-it-is');
    make('lib/src/database/postgres', 'test_models/pool', to, fault: fault);
    return Process.run(Platform.resolvedExecutable, [
      '--enable-asserts',
      p.join(to, 'main.dart'),
      scene,
      '$events',
    ]);
  }

  test('no order of 7 events breaks the pool', () async {
    final result = await run('all', 7);
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    // Each scene got there, and had something to try.
    final states = {
      for (final line in RegExp(
        r'^(\S+): 7 events, (\d+) states, .* to this depth$',
        multiLine: true,
      ).allMatches('${result.stdout}'))
        line[1]!: int.parse(line[2]!),
    };
    expect(states, hasLength(21), reason: '${result.stdout}');
    expect(states.values, everyElement(greaterThan(300)));
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('every fault has a scene that finds it', () {
    expect(finds.keys, unorderedEquals(faults.keys));
  });

  for (final MapEntry(key: fault, value: (scene, says)) in finds.entries) {
    test('the model finds a pool with the fault $fault', () async {
      final result = await run(scene, 7, fault: fault);
      expect(
        '${result.stdout}',
        allOf(contains('FOUND after'), contains(says)),
        reason: '${result.stderr}',
      );
      expect(result.exitCode, 1);
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
}
