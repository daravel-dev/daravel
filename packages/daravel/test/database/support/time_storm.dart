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
  Future<void> Function() close,
});

/// Many callers at once on a driver that [open] makes anew for each storm. One
/// in five belongs to work whose time runs out, and nobody cancels that: the
/// first to notice is whoever looks at the work next, which can be the driver in
/// the middle of a step for others. Each caller must be told one thing, once,
/// those without a limit their row; and every connection must come back.
///
/// The same few seeds each time. `DARAVEL_STORM_SEED` gives the first of them,
/// `DARAVEL_STORM_SECONDS` runs others for that long, from a random one unless
/// it is given. The clock has a part in it: a seed that failed once may need
/// more than one try.
void timeStorms(String name, Future<StormDriver> Function(Random random) open) {
  final environment = Platform.environment;
  final seconds = int.tryParse(environment['DARAVEL_STORM_SECONDS'] ?? '') ?? 0;
  final first =
      int.tryParse(environment['DARAVEL_STORM_SEED'] ?? '') ??
      (seconds > 0 ? Random().nextInt(1 << 30) : 1);
  test(name, () async {
    final watch = Stopwatch()..start();
    for (
      var seed = first;
      seed < first + 8 || watch.elapsed.inSeconds < seconds;
      seed++
    ) {
      final random = Random(seed);
      final on = await open(random);
      final faults = await _Storm(on, random).run();
      unawaited(on.close().catchError((Object _) {}));
      if (faults.isNotEmpty) {
        fail(
          'DARAVEL_STORM_SEED=$seed (${on.setup}):\n'
          '${faults.take(8).join('\n')}',
        );
      }
    }
  }, timeout: Timeout(Duration(seconds: seconds + 60)));
}

final class _Storm {
  _Storm(this.on, this.random);

  static const int _callers = 300;

  final StormDriver on;
  final Random random;
  final List<String> _faults = [];
  final List<CancellationToken> _tokens = [];

  /// Who has not been told anything yet.
  final Set<String> _open = {};
  int _calls = 0;

  /// What went wrong.
  Future<List<String>> run() async {
    final over = Completer<void>();
    unawaited(
      runZonedGuarded(
        () async {
          try {
            await _blow();
            await _settle();
          } finally {
            over.complete();
          }
        },
        (error, stack) => _faults.add('nobody heard of ${_told(error, stack)}'),
      ),
    );
    await over.future;
    return _faults;
  }

  static String _told(Object error, StackTrace stack) =>
      '${error.runtimeType}: $error\n'
      '${'$stack'.split('\n').take(6).join('\n')}';

  Future<void> _blow() async {
    for (var i = 0; i < _callers; i++) {
      final work = random.nextInt(5) == 0 ? _transaction : _read;
      if (random.nextInt(5) > 0) {
        _call('one', work);
      } else if (_tokens.isNotEmpty && random.nextBool()) {
        // One of several that belong to the same work.
        final token = _tokens[max(0, _tokens.length - 1 - random.nextInt(4))];
        _call('one of several', () => token.run(work), isLimited: true);
      } else {
        final token = CancellationToken();
        _tokens.add(token);
        _listen(token);
        final isBefore = random.nextBool();
        if (isBefore) {
          _expire(token);
        }
        _call('one with a limit', () => token.run(work), isLimited: true);
        if (!isBefore) {
          _expire(token);
        }
      }
      if (random.nextInt(40) == 0) {
        await Future<void>.delayed(Duration(milliseconds: random.nextInt(4)));
      }
    }
  }

  Future<void> _read([QueryExecutor? executor]) async {
    final value = random.nextInt(120);
    final sql = on.read(random.nextInt(24));
    final row = (await (executor ?? on.driver).select(sql, [value])).single;
    if (row['n'] != value) {
      _faults.add('asked for $value and got ${row['n']}');
    }
  }

  Future<void> _transaction() => on.driver.transaction((tx) async {
    for (var i = random.nextInt(3); i >= 0; i--) {
      await _read(tx);
    }
  });

  void _call(
    String who,
    Future<void> Function() work, {
    bool isLimited = false,
  }) {
    final name = '$who (${_calls++})';
    _open.add(name);
    work().then<void>(
      (_) => _open.remove(name),
      onError: (Object error, StackTrace stack) {
        _open.remove(name);
        // The time can also pass while the server has the statement: then the
        // error is that of a timeout.
        if (!isLimited ||
            error is Error ||
            '$error'.contains('already completed')) {
          _faults.add('$name got ${_told(error, stack)}');
        }
      },
    );
  }

  /// What an application does when its work is cancelled runs in the middle of
  /// the look that cancels it.
  void _listen(CancellationToken token) {
    switch (random.nextInt(8)) {
      case 0:
        token.onCancel(() => _call('a read of a listener', _read));
      case 1:
        token.onCancel(
          () => _call('a transaction of a listener', _transaction),
        );
      case 2:
        token.onCancel(() {
          // The last ones, which are likely to wait still.
          for (var i = 0; i < 3; i++) {
            _tokens[max(0, _tokens.length - 1 - random.nextInt(8))].cancel(
              'by a listener',
            );
          }
        });
      case 3 when _tokens.length > 1:
        token.follow(_tokens[random.nextInt(_tokens.length - 1)]);
    }
  }

  void _expire(CancellationToken token) => token.expireIn(
    Duration(microseconds: random.nextInt(random.nextBool() ? 4000 : 40000)),
    'its time',
  );

  Future<void> _settle() async {
    final watch = Stopwatch()..start();
    Future<void> until(bool Function() isSo, int seconds) async {
      watch.reset();
      while (!isSo() && watch.elapsed.inSeconds < seconds) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }

    await until(() => _open.isEmpty, 10);
    if (_open.isNotEmpty) {
      _faults.add(
        '${_open.length} were never told anything: ${_open.take(5).join(', ')}',
      );
      return;
    }
    await until(() => on.inFlight() == 0, 3);
    if (on.inFlight() != 0) {
      _faults.add('all were told, and ${on.inFlight()} count as under way');
    }
    // Every connection is there: so many transactions run at once.
    var inside = 0;
    final all = Completer<void>();
    await Future.wait([
      for (var i = 0; i < on.connections; i++)
        on.driver.transaction((_) async {
          if (++inside == on.connections) {
            all.complete();
          }
          await all.future;
        }),
    ]).timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        _faults.add('$inside of ${on.connections} connections came back');
        return const [];
      },
    );
  }
}
