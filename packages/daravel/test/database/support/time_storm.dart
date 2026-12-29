// ignore_for_file: invalid_use_of_internal_member
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A driver for [timeStorms], on a fake server.
typedef StormDriver = ({
  DatabaseDriver driver,

  /// How it was made, for whoever reads of a fault.
  String setup,
  int connections,

  /// The text of a query that gives its one binding back as `n`; those of
  /// another [kind] are other statements.
  String Function(int kind) read,

  /// How many the driver still counts as under way.
  int Function() inFlight,

  /// Whether [error] says that the time of a call was up when the driver had
  /// begun with it. (Before that it is an [OperationCancelledException].)
  bool Function(Object error) isTimeUp,

  /// Whether the server was asked for [value].
  bool Function(int value) wasAsked,

  /// Takes the values that the server is to answer after 40 ms only.
  Set<int> slow,

  /// How often the server had a read to answer when another one came on the same
  /// connection; null for a client that sends each alone.
  int Function()? together,
});

/// Many callers at once on a driver that [open] makes anew for each storm. One
/// in five belongs to work whose time runs out, and nobody cancels that: the
/// first to notice is whoever looks at the work next, which can be the driver in
/// the middle of a step for others. Each caller must be told one thing, once,
/// those without a limit their row; and every connection must come back.
///
/// [open] tells of all that it opens at once, by `onClose`: that is closed
/// whatever happens. Over all storms each of the things that the test is about
/// must have happened ([_Tally]).
///
/// The same few seeds each time. `DARAVEL_STORM_SEED` gives the first of them,
/// `DARAVEL_STORM_SECONDS` runs others for that long, from a random one unless
/// it is given. The clock has a part in it: a seed that failed once may need
/// more than one try.
void timeStorms(
  String name,
  Future<StormDriver> Function(
    Random random,
    void Function(Future<void> Function() close) onClose,
  )
  open,
) {
  final environment = Platform.environment;
  final seconds = int.tryParse(environment['DARAVEL_STORM_SECONDS'] ?? '') ?? 0;
  final first =
      int.tryParse(environment['DARAVEL_STORM_SEED'] ?? '') ??
      (seconds > 0 ? Random().nextInt(1 << 30) : 1);
  test(name, () async {
    final tally = _Tally();
    final watch = Stopwatch()..start();
    for (
      var seed = first;
      seed < first + 8 || watch.elapsed.inSeconds < seconds;
      seed++
    ) {
      var setup = 'not open yet';
      final faults = <String>[];
      final closes = <Future<void> Function()>[];
      final over = Completer<void>();
      unawaited(
        runZonedGuarded(
          () async {
            try {
              final random = Random(seed);
              final on = await open(random, closes.add);
              setup = on.setup;
              await _Storm(on, random, faults, tally).run();
            } catch (error, stack) {
              faults.add('the storm ended with ${_told(error, stack)}');
            } finally {
              // All of them, the last first, and none waits for another: a
              // driver whose server has gone ends sooner.
              await Future.wait([
                for (final close in closes.reversed) _close(close, faults),
              ]);
              // What is told late is told now.
              await Future<void>.delayed(const Duration(milliseconds: 5));
              over.complete();
            }
          },
          (error, stack) =>
              faults.add('nobody heard of ${_told(error, stack)}'),
        ),
      );
      await over.future;
      if (faults.isNotEmpty) {
        fail(
          'DARAVEL_STORM_SEED=$seed ($setup):\n${faults.take(8).join('\n')}',
        );
      }
    }
    expect(tally.missing, isEmpty, reason: 'the storms had $tally');
  }, timeout: Timeout(Duration(minutes: 5, seconds: seconds)));
}

Future<void> _close(Future<void> Function() close, List<String> faults) async {
  try {
    await close().timeout(const Duration(seconds: 60));
  } catch (error, stack) {
    faults.add('a close ended with ${_told(error, stack)}');
  }
}

String _told(Object error, StackTrace stack) =>
    '${error.runtimeType}: $error\n'
    '${'$stack'.split('\n').take(6).join('\n')}';

/// What the storms must have had, or they would say nothing.
final class _Tally {
  /// Null for a client that never sends reads together.
  int? together = 0;

  /// Reads whose time was up before the server was asked, though they had some
  /// left when they came; and after that.
  int late = 0;
  int lateUnderWay = 0;

  /// Calls that a listener cancelled.
  int cancelled = 0;

  List<String> get missing => [
    if (together == 0) 'reads that went out together',
    if (late == 0) 'a time that passed while a read waited',
    if (lateUnderWay == 0) 'a time that passed while a read was under way',
    if (cancelled == 0) 'a cancel',
  ];

  @override
  String toString() =>
      '$together together, $late late, $lateUnderWay late under way, '
      '$cancelled cancelled';
}

final class _Storm {
  _Storm(this.on, this.random, this._faults, this._tally);

  static const int _callers = 300;

  final StormDriver on;
  final Random random;
  final List<String> _faults;
  final _Tally _tally;
  final List<CancellationToken> _tokens = [];

  /// Who has not been told anything yet.
  final Set<String> _open = {};
  int _calls = 0;

  /// The value of the next read. No two have the same, so an answer that goes
  /// to another is seen.
  int _value = 1000;

  Future<void> run() async {
    await _blow();
    await _settle();
    _tally.together = switch (on.together) {
      null => null,
      final together => (_tally.together ?? 0) + together(),
    };
  }

  Future<void> _blow() async {
    // Nobody waits yet: these are sent at once, and their time is up before the
    // server answers. The others wait until it was asked: so many calls can keep
    // this isolate busy for as long as the first ones have.
    final first = <int>[];
    for (var i = 0; i < on.connections; i++) {
      first.add(_value);
      on.slow.add(_value);
      _callRead(
        'one of the first',
        CancellationToken()
          ..expireIn(Duration(milliseconds: 20 + random.nextInt(15)), _itsTime),
      );
    }
    final watch = Stopwatch()..start();
    while (!first.every(on.wasAsked) && watch.elapsedMilliseconds < 20) {
      await Future<void>.delayed(Duration.zero);
    }
    for (var i = 0; i < _callers; i++) {
      if (random.nextInt(5) > 0) {
        _callAny('one');
      } else if (_tokens.isNotEmpty && random.nextBool()) {
        // One of several that belong to the same work.
        _callAny(
          'one of several',
          _tokens[max(0, _tokens.length - 1 - random.nextInt(4))],
        );
      } else {
        final token = CancellationToken();
        _tokens.add(token);
        _listen(token);
        final isBefore = random.nextBool();
        if (isBefore) {
          _expire(token);
        }
        _callAny('one with a limit', token);
        if (!isBefore) {
          _expire(token);
        }
      }
      if (random.nextInt(40) == 0) {
        await Future<void>.delayed(Duration(milliseconds: random.nextInt(4)));
      }
    }
  }

  void _callAny(String who, [CancellationToken? token]) =>
      random.nextInt(5) == 0
      ? _call('$who, a transaction', _transaction, token: token)
      : _callRead(who, token);

  void _callRead(String who, [CancellationToken? token]) {
    final value = _value++;
    if (token != null && random.nextInt(3) == 0) {
      on.slow.add(value);
    }
    _call(who, () => _read(on.driver, value), token: token, value: value);
  }

  Future<void> _read(QueryExecutor executor, int value) async {
    final sql = on.read(random.nextInt(24));
    final row = (await executor.select(sql, [value])).single;
    if (row['n'] != value) {
      _faults.add('asked for $value and got ${row['n']}');
    }
  }

  Future<void> _transaction() => on.driver.transaction((tx) async {
    for (var i = random.nextInt(3); i >= 0; i--) {
      await _read(tx, _value++);
    }
  });

  /// Calls [work], within that of [token] if it is given; [value] is that of a
  /// read.
  void _call(
    String who,
    Future<void> Function() work, {
    CancellationToken? token,
    int? value,
  }) {
    final name = '$who (${_calls++})';
    _open.add(name);
    final hadTime =
        token != null && !token.isCancelled && token.remaining != Duration.zero;
    (token == null ? work() : token.run(work)).then<void>(
      (_) => _open.remove(name),
      onError: (Object error, StackTrace stack) {
        _open.remove(name);
        final isTimeUp = on.isTimeUp(error);
        if (token == null ||
            !isTimeUp && error is! OperationCancelledException) {
          _faults.add('$name got ${_told(error, stack)}');
          return;
        }
        final reason = error is OperationCancelledException
            ? error.reason
            : null;
        if (reason == _byListener) {
          _tally.cancelled++;
        } else if (value != null && (isTimeUp || reason == _itsTime)) {
          if (on.wasAsked(value)) {
            _tally.lateUnderWay++;
          } else if (hadTime) {
            _tally.late++;
          }
        }
      },
    );
  }

  static const String _itsTime = 'its time';
  static const String _byListener = 'by a listener';

  /// What an application does when its work is cancelled runs in the middle of
  /// the look that cancels it.
  void _listen(CancellationToken token) {
    switch (random.nextInt(8)) {
      case 0:
        token.onCancel(() => _callRead('a read of a listener'));
      case 1:
        token.onCancel(
          () => _call('a transaction of a listener', _transaction),
        );
      case 2:
        token.onCancel(() {
          // The last ones, which are likely to wait still.
          for (var i = 0; i < 3; i++) {
            _tokens[max(0, _tokens.length - 1 - random.nextInt(8))].cancel(
              _byListener,
            );
          }
        });
      case 3 when _tokens.length > 1:
        token.follow(_tokens[random.nextInt(_tokens.length - 1)]);
    }
  }

  void _expire(CancellationToken token) => token.expireIn(
    Duration(microseconds: random.nextInt(random.nextBool() ? 4000 : 40000)),
    _itsTime,
  );

  /// How long nothing may move before it counts as a hang.
  static const Duration _patience = Duration(seconds: 15);

  /// Waits until [isSo], as long as [moved] changes now and then. Null, or how
  /// long nothing did. Only the time counts in which this isolate ran: a machine
  /// that stood still for ten seconds has not kept anybody waiting.
  Future<String?> _until(bool Function() isSo, int Function() moved) async {
    final watch = Stopwatch()..start();
    var last = moved();
    var idle = Duration.zero;
    var at = watch.elapsed;
    while (!isSo()) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
      final now = watch.elapsed;
      final passed = now - at;
      at = now;
      if (moved() != last) {
        last = moved();
        idle = Duration.zero;
      } else if ((idle += passed < _turn ? passed : _turn) > _patience) {
        return 'nothing moved for ${idle.inSeconds} s, after '
            '${now.inSeconds} s of waiting';
      }
    }
    return null;
  }

  static const Duration _turn = Duration(milliseconds: 100);

  Future<void> _settle() async {
    if (await _until(() => _open.isEmpty, () => _open.length)
        case final waited?) {
      _faults.add(
        '${_open.length} were never told anything ($waited): '
        '${_open.take(5).join(', ')}',
      );
      return;
    }
    if (await _until(() => on.inFlight() == 0, on.inFlight)
        case final waited?) {
      _faults.add(
        'all were told, and ${on.inFlight()} count as under way ($waited)',
      );
    }
    // Every connection is there: so many transactions run at once.
    var inside = 0;
    var ended = 0;
    final all = Completer<void>();
    final each = [
      for (var i = 0; i < on.connections; i++)
        on.driver
            .transaction((_) async {
              inside++;
              await all.future;
            })
            .then<void>(
              (_) {},
              onError: (Object error, StackTrace stack) => _faults.add(
                'a transaction at the end got ${_told(error, stack)}',
              ),
            )
            .whenComplete(() => ended++),
    ];
    try {
      if (await _until(
            () => inside == on.connections || ended > 0,
            () => inside,
          )
          case final waited?) {
        _faults.add(
          '$inside of ${on.connections} connections came back ($waited)',
        );
      }
    } finally {
      all.complete();
    }
    if (await _until(() => ended == each.length, () => ended)
        case final waited?) {
      _faults.add('${each.length - ended} transactions never end ($waited)');
    }
  }
}
