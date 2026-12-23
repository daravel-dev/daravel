// What the core made of a connection against what dart:io made of it.
import 'dart:convert';

import 'differential.dart';

/// In what way the two differ. The rule of these tests: the core may refuse
/// more than dart:io, it never accepts more, and it never reads the length
/// of a body otherwise.
enum Kind {
  /// The core gave the application a whole request that dart:io did not.
  acceptsMore,

  /// Both gave a request whole, with another body.
  body,

  /// Both gave a request whole, with another method, target or version.
  line,

  /// Both gave a request whole, with other headers.
  headers,

  /// Both answered a request, with another status or body.
  answer,

  /// Both gave the same answer, one as HTTP/1.0.
  version,

  /// Only one said `100 Continue`.
  goAhead,

  /// The core refused what dart:io served or waits for.
  refusesMore,

  /// Both refused, but not in the same way: the status, or whether the
  /// application heard of the request.
  refusal,

  /// The core waits for more of a request that dart:io refused or served.
  waits,

  /// After the same requests the core closed and dart:io did not.
  closes,

  /// After the same requests the core goes on and dart:io closed.
  goesOn,
}

/// One difference, at the request with number [at] (from 0).
final class Difference {
  Difference(
    this.kind,
    this.at,
    this.detail, {
    this.io,
    this.core,
    this.ioAnswer,
    this.coreAnswer,
    this.header,
  });

  final Kind kind;
  final int at;
  final String detail;

  /// What the application got there, and what was answered.
  final Got? io, core;
  final Answer? ioAnswer, coreAnswer;

  /// The name of the header, for [Kind.headers].
  final String? header;

  @override
  String toString() => '${kind.name} at request ${at + 1}: $detail';
}

/// Every difference between the two until their connections part; what
/// comes after that is not the same place in the bytes.
List<Difference> differences(Seen io, Seen core) {
  final all = <Difference>[];
  final ioAnswers = _final(io), coreAnswers = _final(core);
  final ahead = io.answers.length - ioAnswers.length;
  final coreAhead = core.answers.length - coreAnswers.length;
  if (ahead != coreAhead) {
    all.add(Difference(Kind.goAhead, 0, '$ahead times / $coreAhead times'));
  }
  for (var i = 0; ; i++) {
    final a = i < io.got.length ? io.got[i] : null;
    final b = i < core.got.length ? core.got[i] : null;
    final aAnswer = i < ioAnswers.length ? ioAnswers[i] : null;
    final bAnswer = i < coreAnswers.length ? coreAnswers[i] : null;
    Difference differ(Kind kind, String detail, {String? header}) => Difference(
      kind,
      i,
      detail,
      io: a,
      core: b,
      ioAnswer: aAnswer,
      coreAnswer: bAnswer,
      header: header,
    );
    if (a != null && b != null && a.isWhole && b.isWhole) {
      if (a.method != b.method ||
          a.uri != b.uri ||
          a.path != b.path ||
          a.query != b.query ||
          a.protocol != b.protocol) {
        all.add(
          differ(
            Kind.line,
            '${a.method} ${a.uri} ${a.protocol} / '
            '${b.method} ${b.uri} ${b.protocol}',
          ),
        );
      }
      for (final name in {...a.headers.keys, ...b.headers.keys}) {
        final x = a.headers[name], y = b.headers[name];
        if (jsonEncode(x) != jsonEncode(y)) {
          all.add(
            differ(
              Kind.headers,
              '$name: ${jsonEncode(x)} / ${jsonEncode(y)}',
              header: name,
            ),
          );
        }
      }
      if (a.body != b.body) {
        all.add(differ(Kind.body, '${a.body} / ${b.body}'));
        return all;
      }
      if (aAnswer?.status != bAnswer?.status ||
          aAnswer?.body != bAnswer?.body) {
        all.add(differ(Kind.answer, '$aAnswer / $bAnswer'));
      } else if (aAnswer?.version != bAnswer?.version) {
        all.add(differ(Kind.version, '$aAnswer / $bAnswer'));
      }
      continue;
    }
    if (b != null && b.isWhole) {
      return all
        ..add(differ(Kind.acceptsMore, '${_state(a, aAnswer, io)} / $b'));
    }
    // The core has no whole request here: it refused, waits, or is done.
    final coreRefused = bAnswer != null && bAnswer.status >= 400;
    final ioRefused = aAnswer != null && aAnswer.status >= 400;
    final states = '${_state(a, aAnswer, io)} / ${_state(b, bAnswer, core)}';
    if (a != null && a.isWhole) {
      return all..add(
        differ(
          core.closed || coreRefused ? Kind.refusesMore : Kind.waits,
          states,
        ),
      );
    }
    if (coreRefused || b?.broken != null) {
      if (!io.closed && !ioRefused && a?.broken == null) {
        // Between requests, or in the middle of one.
        return all..add(differ(Kind.refusesMore, states));
      }
      if (aAnswer?.status != bAnswer?.status ||
          a?.broken != b?.broken ||
          (a == null) != (b == null)) {
        all.add(differ(Kind.refusal, states));
      }
      if (io.closed != core.closed) {
        all.add(differ(core.closed ? Kind.closes : Kind.goesOn, states));
      }
      return all;
    }
    if (ioRefused || a?.broken != null) {
      return all..add(differ(Kind.waits, states));
    }
    if ((a == null) != (b == null)) {
      // One told the application of a head whose body is to come.
      all.add(differ(core.closed ? Kind.refusesMore : Kind.waits, states));
      return all;
    }
    if (io.closed != core.closed) {
      all.add(differ(core.closed ? Kind.closes : Kind.goesOn, states));
    }
    return all;
  }
}

/// The answers without the `100 Continue` before them.
List<Answer> _final(Seen seen) => [
  for (final answer in seen.answers)
    if (answer.status != 100) answer,
];

String _state(Got? got, Answer? answer, Seen seen) => [
  if (got != null) '$got' else 'no request',
  if (answer != null) 'answer $answer',
  if (seen.closed) 'closed' else 'open',
].join(', ');
