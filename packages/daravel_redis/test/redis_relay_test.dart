import 'dart:convert';

import 'package:test/test.dart';

import 'support/redis_relay.dart';

/// TCP gives bytes, not commands and answers: the relay must not take a part
/// of one for the whole, wherever it is cut.
void main() {
  const evalSha = '*3\r\n\$7\r\nEVALSHA\r\n\$3\r\nabc\r\n\$1\r\n0\r\n';
  const eval = '*3\r\n\$4\r\nEVAL\r\n\$1\r\nx\r\n\$1\r\n0\r\n';
  const get = '*2\r\n\$3\r\nGET\r\n\$4\r\nEVAL\r\n';
  const unknown = '-NOSCRIPT No matching script.\r\n';
  const counted = '*2\r\n:1\r\n:0\r\n';

  for (final (what, command, reply, hasRun) in [
    ('a script', eval, counted, true),
    ('a script the server does not know', evalSha, unknown, false),
    ('another command', get, '\$1\r\n1\r\n', false),
  ]) {
    test('$what, cut anywhere', () {
      final (sent, answered) = (latin1.encode(command), latin1.encode(reply));
      for (var i = 1; i < sent.length; i++) {
        for (var j = 1; j < answered.length; j++) {
          final relayed = RelayedAnswers()
            ..sent(sent.sublist(0, i))
            ..sent(sent.sublist(i));
          final where = 'command cut at $i, answer at $j';
          expect(
            relayed.answered(answered.sublist(0, j)),
            isNull,
            reason: where,
          );
          final whole = relayed.answered(answered.sublist(j))!;
          expect(whole.hasRun, hasRun, reason: where);
          expect(whole.bytes, answered, reason: where);
        }
      }
    });
  }

  test('byte by byte, one after the other', () {
    final relayed = RelayedAnswers();
    final runs = <bool>[];
    for (final (command, reply) in const [
      (evalSha, unknown),
      (eval, counted),
      (get, '\$-1\r\n'),
    ]) {
      for (final byte in latin1.encode(command)) {
        relayed.sent([byte]);
      }
      for (final byte in latin1.encode(reply)) {
        if (relayed.answered([byte]) case (bytes: _, :final hasRun)) {
          runs.add(hasRun);
        }
      }
    }
    expect(runs, [false, true, false]);
  });
}
