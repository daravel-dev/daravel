/// Writes the pool as the model runs it: the source as it is, with [_names]
/// from `sim.dart` in place of its imports, and a look inside at the end.
library;

import 'dart:io';

const String _names = '''
import 'dart:async';
import 'dart:collection';
import 'dart:math';

import 'sim.dart' as pg;
import 'sim.dart';
import 'pg_alarm.dart';
''';

/// Lines whose loss the model has to find: a name, what stands in the pool,
/// and what is put in its place.
const Map<String, (String, String)> faults = {
  // A connection less, and nobody who waits is told.
  'lost-waiter': (
    '''
    if (_nextWaiter() case final waiter?) {
      waiter.turn.complete(null);
    } else {
      _taken--;
    }
''',
    '    _taken--;\n',
  ),
  'two-owners': ('return _free.removeLast();', 'return _free.last;'),
  'count-after-connect': (
    '''
        if (!connection.isSpent || _isClosing || pgNow() >= deadline) {
          await _drop(connection);
          rethrow;
''',
    '''
        if (!connection.isSpent || _isClosing || pgNow() >= deadline) {
          _all.remove(connection);
          unawaited(connection.close(force: true));
          rethrow;
''',
  ),
  // A close with force leaves those in use alone.
  'endless-close': (
    '''
      if (force)
        for (final connection in _all.difference(free.toSet()))
          connection.close(force: true),
''',
    '',
  ),
  'close-forgets-readers': (
    '''
    _alarm.stop();
    for (final waiting in [_waiters, _readers]) {
''',
    '''
    _alarm.stop();
    for (final waiting in [_waiters]) {
''',
  ),
  // Who got a place while the pool closed keeps it.
  'place-after-close': (
    '''
    if (connection == null) {
      _giveUpPlace();
    } else {
''',
    '''
    if (connection != null) {
''',
  ),
  // Advisory locks stay for the next.
  'locks-stay': ('      !connection.mayHoldLocks;', '      true;'),
  'spent-goes-on': (
    '''
      !connection.isBusy &&
      !connection.isSpent &&
''',
    '''
      !connection.isBusy &&
''',
  ),
  // The alarm is not set again for the next.
  'one-alarm': ('        next = min(next, waiting.first.deadline);\n', ''),
  // A line is over while an answer is still to come.
  'not-quiet': ('    if (line.connection.isBusy) {\n', '    if (false) {\n'),
  'reads-not-filled': (
    '''
        // Perhaps this line, now that another does not move.
        _reserve();
      }
      _fill();
''',
    '''
        // Perhaps this line, now that another does not move.
        _reserve();
      }
''',
  ),
  // Those of the review: a read joins behind one that is being cancelled.
  'joins-cancelled': (
    '          line.connection.takesReads &&\n          _isUsable(',
    '          _isUsable(',
  ),
  // The driver closes again, with force, when the first close takes long.
  'second-close': (
    '    _isClosing = true;\n    _alarm.stop();\n',
    '''
    if (_isClosing) {
      await Future.wait([for (final connection in _all) connection.closed]);
      return;
    }
    _isClosing = true;
    _alarm.stop();
''',
  ),
  'dead-one': (
    '      connection.isOpen &&\n      connection.queries',
    '      connection.queries',
  ),
  // A line that does not move is kept like any other, or counts like one.
  'slow-is-kept': (
    '          (now == null || line.connection.moves(now))) {',
    '          true) {',
  ),
  'slow-counts': (
    '        if (line.connection.moves(now)) {\n          moving++;\n        }\n',
    '        moving++;\n',
  ),
  'room-kept-empty': (
    '''
        _reserve();
      }
      _fill();
      return;
''',
    '''
        _reserve();
        return;
      }
      _fill();
      return;
''',
  ),
  // A line stays kept for one who waits no more.
  'kept-for-nobody': (
    '''
    _promised = min(_promised, _waiters.length);
    _reserve();
''',
    '    _promised = min(_promised, _waiters.length);\n',
  ),
  // A new line is not kept, though the one that is does not move.
  'new-line-unseen': (
    '''
      _fill(before: waiter.deadline);
      _reserve();
''',
    '''
      _fill(before: waiter.deadline);
      if (_lines.where((one) => one._isReserved).length < _waiters.length) {
        _reserve();
      }
''',
  ),
  // The server refused another connection: its place is still counted, is
  // still to be had, or is not for those that wait once the pause is over.
  'refused-counts': (
    '          _taken--;\n          _room = _taken;\n',
    '          _room = _taken;\n',
  ),
  'refused-has-room': ('          _room = _taken;\n', ''),
  'grows-for-the-next': (
    '''
      _taken++;
      waiter.turn.complete(null);
    }
''',
    '''
      _waiters.addFirst(waiter);
      return;
    }
''',
  ),
  // Nobody asks again for those that wait.
  'asks-no-more': (
    '          _recovery.by(_growsAt);\n',
    '          if (_taken < 0) _recovery.by(_growsAt);\n',
  ),
  // Who gives up stays in the queue, or keeps what it was given in the same
  // turn, or what was being opened for it; or the pool goes on for it after the
  // server refused a connection.
  'leaver-stays': (
    '    if (_waiters.remove(waiter) || _readers.remove(waiter)) {\n',
    '    if (_waiters.isEmpty && _readers.isEmpty) {\n',
  ),
  'leaver-keeps': (
    '''
    if (connection != null) {
      giveBack(connection, pgNow(), null)?.ignore();
    } else {
      _giveUpPlace();
    }
''',
    '',
  ),
  'late-is-lost': ('          giveBack(got);\n', ''),
  'waits-for-a-leaver': (
    '    asker?.ensureWaits(); // Its place is given up already.\n',
    '',
  ),
  // Two that the pool had.
  'promised-to-nobody': (
    'if (line._isReserved && _promised < _waiters.length) {',
    'if (line._isReserved) {',
  ),
  'promise-stays': ('    _promised = min(_promised, _waiters.length);\n', ''),
};

String _once(String text, String from, String to, String what) {
  if (from.allMatches(text).length != 1) {
    throw StateError(
      '$what: not there once, but '
      '${from.allMatches(text).length} times:\n$from',
    );
  }
  return text.replaceFirst(from, to);
}

/// The program in [to], from the sources in [postgres] and the model in
/// [model]; without the lines of [fault].
void make(String postgres, String model, String to, {String? fault}) {
  Directory(to).createSync(recursive: true);
  for (final name in ['sim.dart', 'play.dart', 'main.dart']) {
    File('$model/$name').copySync('$to/$name');
  }
  var pool = File('$postgres/pg_pool.dart').readAsStringSync();
  if (fault != null) {
    final (from, by) = faults[fault]!;
    pool = _once(pool, from, by, fault);
  }
  // Here a timer is exact, and rings at a microsecond.
  pool = _once(
    pool,
    'deadline - pgNow() + 999',
    'deadline - pgNow()',
    'a rest',
  );
  // That the pause after a refusal is over is an event of its own.
  pool = _once(
    pool,
    '      return _room < _settings.maxConnections ? _growsAt : never;\n',
    '      return never;\n',
    'the pause that began anew',
  );
  pool = _once(
    pool,
    '_growsAt = pgNow() + _pause',
    'world.isPaused = true',
    'the pause',
  );
  pool = _once(
    pool,
    'pgNow() >= _growsAt',
    '!world.isPaused',
    'the end of the pause',
  );
  pool = _once(
    pool,
    '_recovery.by(_growsAt)',
    'world.asksAgain = true',
    'the alarm after the pause',
  );
  final rest = pool.split('\n').where((line) => !line.startsWith('import '));
  File('$to/pg_pool.dart').writeAsStringSync(
    '$_names${rest.join('\n')}\n${File('$model/look.txt').readAsStringSync()}',
  );
  var alarm = File('$postgres/pg_alarm.dart').readAsStringSync();
  alarm = _once(
    alarm,
    '  // The start first: the first reading makes it.\n'
        '  final start = _start;\n'
        '  return ProcessClock.now - start;\n',
    '  return world.now;\n',
    'the clock',
  );
  alarm = _once(
    alarm,
    'final int _start = ProcessClock.now;\n',
    '',
    'the start of the clock',
  );
  alarm = _once(
    alarm,
    'Zone.root.createTimer',
    'world.zone.createTimer',
    'the timer',
  );
  alarm = _once(
    alarm,
    'deadline - pgNow() + 1000',
    'deadline - pgNow()',
    'the wait',
  );
  File('$to/pg_alarm.dart').writeAsStringSync(
    _once(
      alarm,
      "import '../../foundation/process_clock.dart';",
      "import 'sim.dart';",
      'the import',
    ),
  );
}

void main(List<String> args) =>
    make(args[0], args[1], args[2], fault: args.length > 3 ? args[3] : null);
