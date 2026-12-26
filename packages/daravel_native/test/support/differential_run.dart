// Sends a case to both engines and says which differences no table knows.
import 'dart:async';

import 'differential.dart';
import 'differential_cases.dart';
import 'differential_judge.dart';
import 'differential_tables.dart';

/// What came of one comparison.
final class Verdict {
  Verdict(
    this.reasons,
    this.unknown,
    this.story, {
    required this.isServedAlike,
    required this.isEngineRefusal,
  });

  /// What the tables know of the differences.
  final Set<Reason> reasons;

  /// The differences they do not know.
  final List<Difference> unknown;

  /// Whether both gave the application every request, and the same ones.
  final bool isServedAlike;

  /// Whether the engine behind the core refused, not its parser.
  final bool isEngineRefusal;

  /// Bytes and both sides, for a message.
  final String story;
}

/// The same application on both engines.
final class Pair {
  Pair._(this.io, this.core);

  final Side io, core;

  /// With the low limits of [Side.start], or with none.
  static Future<Pair> start({bool limits = true}) async {
    Future<Side> side({required bool core}) => limits
        ? Side.start(core: core)
        : Side.start(
            core: core,
            headBytes: null,
            lineBytes: null,
            fields: null,
            body: null,
          );
    return Pair._(await side(core: false), await side(core: true));
  }

  Future<void> stop() => Future.wait([io.stop(), core.stop()]);

  /// [one] and [second] behind it, in one write, or cut in pieces at
  /// [cuts], or ([later]) with [second] only once the server is quiet.
  Future<Verdict> compare(
    Case one, {
    List<int> cuts = const [],
    bool later = false,
    Duration quiet = const Duration(milliseconds: 60),
  }) async {
    final whole = [...one.all, ...second];
    final at = later ? [one.all.length] : cuts;
    final parts = [
      for (var i = 0; i <= at.length; i++)
        whole.sublist(
          i == 0 ? 0 : at[i - 1],
          i == at.length ? whole.length : at[i],
        ),
    ];
    final sent = Sent(
      one.bytes,
      before: one.before.length,
      beginsWithBody: one.before.isNotEmpty && one.before.first.last != _lf,
    );
    var wait = quiet;
    while (true) {
      final [a, b] = await Future.wait([
        for (final side in [io, core])
          side.talk(parts, quiet: wait, untilQuiet: later ? 1 : null),
      ]);
      final reasons = <Reason>{};
      final unknown = <Difference>[];
      for (final difference in differences(a, b)) {
        final reason = reasonFor(sent, difference);
        reason == null ? unknown.add(difference) : reasons.add(reason);
      }
      // A busy machine is late: what no table knows is asked again, with
      // more patience, before it counts.
      if (unknown.isNotEmpty) {
        if (_patience.where((longer) => longer > wait).firstOrNull
            case final longer?) {
          wait = longer;
          continue;
        }
      }
      // Two that are both late look alike. The second request closes the
      // connection, so one still open on both sides waits for more, or was
      // not given the time to answer.
      if (unknown.isEmpty && wait < _secondLook && !a.closed && !b.closed) {
        wait = _secondLook;
        continue;
      }
      return Verdict(
        reasons,
        unknown,
        '${one.name}: ${_clipped(shown(whole))}\n'
        '${at.isEmpty ? 'in one write' : 'cut at ${at.join(', ')}'}'
        '${later ? ', the second request later' : ''}\n'
        '${unknown.map((difference) => _clipped('* $difference')).join('\n')}\n'
        'dart:io\n${_clipped('$a')}\ncore\n${_clipped('$b')}',
        isServedAlike:
            reasons.isEmpty &&
            unknown.isEmpty &&
            b.got.length == one.before.length + 2 &&
            b.got.every((got) => got.isWhole),
        isEngineRefusal: b.answers.any((answer) => answer.isEngineRefusal),
      );
    }
  }

  /// What a plain request without a body ends with.
  static const int _lf = 10;

  static const Duration _secondLook = Duration(milliseconds: 400);
  static const List<Duration> _patience = [
    Duration(milliseconds: 1500),
    Duration(seconds: 6),
  ];
}

String _clipped(String text) =>
    text.length <= 4000 ? text : '${text.substring(0, 4000)}…';

/// Runs [work] for each of [items], [most] at a time.
Future<void> eachOf<T>(
  Iterable<T> items,
  Future<void> Function(T item) work, {
  int most = 48,
}) async {
  final iterator = items.iterator;
  Future<void> worker() async {
    while (iterator.moveNext()) {
      await work(iterator.current);
    }
  }

  await Future.wait([for (var i = 0; i < most; i++) worker()]);
}
