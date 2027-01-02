import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

/// A case by chance: JSON that both sides read, with its `kind`.
typedef Case = Map<String, Object?>;

/// What one part of `bin/by_chance.dart` (validation, queries, writes) makes,
/// asks and compares.
abstract interface class Chance {
  /// A case out of [random] alone.
  Case make(Random random);

  /// Whether the difference [one] could show is none that the guide tells of.
  bool isFair(Case one);

  /// The SQL that both sides need before [one] on [driver] (its name in Laravel).
  List<String> before(Case one, String driver);

  /// What Daravel makes of [one]. An error of it may be thrown.
  Future<Object?> answer(Case one);

  /// [one] with something taken away, the biggest parts first.
  Iterable<Case> smaller(Case one);

  /// In what [laravel] and [daravel] differ, in a word or two, or null.
  String? difference(Case one, Object? laravel, Object? daravel);

  /// What the differences of one cause have in common.
  String family(Case one);
}

/// The real Laravel: `by_chance.php`, which answers line by line.
final class Judge {
  Judge._(this._process) {
    _process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) => _waiting.removeAt(0).complete(line),
          onDone: () {
            for (final waiting in _waiting) {
              waiting.completeError(StateError('Laravel has ended.'));
            }
            _waiting.clear();
            _isOver = true;
          },
        );
  }

  static Future<Judge> start(List<String> command) async {
    final process = await Process.start(command.first, command.sublist(1));
    unawaited(stderr.addStream(process.stderr));
    return Judge._(process);
  }

  final Process _process;
  final List<Completer<String>> _waiting = [];
  bool _isOver = false;

  Future<Object?> ask(Case one) async {
    if (_isOver) {
      throw StateError('Laravel has ended.');
    }
    final answer = Completer<String>();
    _waiting.add(answer);
    _process.stdin.writeln(jsonEncode(one));
    return jsonDecode(await answer.future);
  }

  /// Ends it, and gives its exit code.
  Future<int> end() async {
    await _process.stdin.close();
    return _process.exitCode;
  }
}

/// [value] as PHP's `json_encode` shows it: a map whose keys are 0, 1, 2, ...
/// is a list, and so is an empty one.
Object? asPhp(Object? value) => switch (value) {
  final Map<Object?, Object?> map => _mapAsPhp(map),
  final Iterable<Object?> list => [for (final item in list) asPhp(item)],
  _ => value,
};

Object? _mapAsPhp(Map<Object?, Object?> map) {
  var next = 0;
  return map.keys.every((key) => '$key' == '${next++}')
      ? [for (final item in map.values) asPhp(item)]
      : {
          for (final MapEntry(:key, :value) in map.entries)
            '$key': asPhp(value),
        };
}

/// Whether [a] and [b] are the same JSON, in whatever order the keys of a map
/// are. 1 and 1.0 are two.
bool sameJson(Object? a, Object? b) {
  if (a is List && b is List) {
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (!sameJson(a[i], b[i])) {
        return false;
      }
    }
    return true;
  }
  if (a is Map && b is Map) {
    return a.length == b.length &&
        a.entries.every(
          (entry) =>
              b.containsKey(entry.key) && sameJson(entry.value, b[entry.key]),
        );
  }
  return a.runtimeType == b.runtimeType && a == b;
}

/// Picks of chance.
extension Picks on Random {
  T one<T>(List<T> of) => of[nextInt(of.length)];

  /// True in [percent] of a hundred.
  bool chance(int percent) => nextInt(100) < percent;

  /// From [low] to [high], both included.
  int from(int low, int high) => low + nextInt(high - low + 1);

  /// [count] of them, each once, in any order.
  List<T> some<T>(List<T> of, int count) =>
      ([...of]..shuffle(this)).take(count).toList();
}
