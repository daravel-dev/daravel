// The native core against dart:io: the same bytes over a raw socket to the
// same application. The parser of the core faces the internet; where it
// reads a request otherwise than dart:io does, a second one can be smuggled
// in. The rule: the core may refuse more than dart:io, it never accepts
// more, and it never reads the length of a body otherwise.
//
// The intended differences are in one table (support/differential_tables
// .dart) with their reasons; any other fails. What is against the rule is
// in the second table there, and its cases are skipped with its number;
// DARAVEL_DIFFERENTIAL_FINDINGS=1 runs them too.
@Timeout(Duration(minutes: 2))
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../support/differential.dart';
import '../support/differential_cases.dart';
import '../support/differential_run.dart';
import '../support/differential_tables.dart';

void main() {
  if (differentialUnavailable() case final reason?) {
    test('the core and dart:io', () {}, skip: reason);
    return;
  }
  final withFindings =
      Platform.environment['DARAVEL_DIFFERENTIAL_FINDINGS'] == '1';
  String? skipped(String name) {
    final finding = findingOf(name);
    return finding == null || withFindings ? null : 'finding $finding';
  }

  late Pair limited, unlimited;
  // Asked side by side, as most of the time goes into waiting; each test
  // then judges its own.
  final asked = <String, List<Verdict>>{};
  setUpAll(() async {
    limited = await Pair.start();
    unlimited = await Pair.start(limits: false);
    await eachOf(cases.where((one) => skipped(one.name) == null), (one) async {
      asked[one.name] = await Future.wait([
        for (final later in [false, true])
          limited.compare(
            one,
            later: later,
            quiet: const Duration(milliseconds: 250),
          ),
      ]);
    }, most: 24);
  });
  tearDownAll(() => Future.wait([limited.stop(), unlimited.stop()]));

  final used = <String>{};
  var ran = 0;
  void judge(Verdict verdict) {
    used.addAll(verdict.reasons.map((reason) => reason.name));
    expect(
      [
        for (final difference in verdict.unknown) difference.kind.name,
        for (final finding in verdict.findings) 'finding ${finding.number}',
      ],
      isEmpty,
      reason: verdict.story,
    );
  }

  test('the names of the cases are their own, and those of the findings '
      'are cases', () {
    final names = {for (final one in cases) one.name};
    expect(names, hasLength(cases.length));
    for (final finding in findings) {
      expect(names, containsAll(finding.cases));
    }
  });

  for (final one in cases) {
    test(one.name, () {
      ran++;
      asked[one.name]!.forEach(judge);
    }, skip: skipped(one.name));
  }

  group('without limits', () {
    for (final name in [
      'length "999999999999999"',
      'length "1000000000000000"',
      'length "9007199254740991"',
      'length "9007199254740992"',
      'chunk size "7fffffff"',
      'chunk size "80000000"',
      'chunk size "ffffffff"',
      'chunk size "100000003"',
      'chunk size "7fffffffffffffff"',
      'chunk size "10000000000000003"',
    ]) {
      test(
        name,
        () async => judge(
          await unlimited.compare(cases.singleWhere((one) => one.name == name)),
        ),
        skip:
            const {
                  'length "1000000000000000"',
                  'length "9007199254740991"',
                  'chunk size "80000000"',
                  'chunk size "ffffffff"',
                  'chunk size "100000003"',
                }.contains(name) &&
                !withFindings
            ? 'finding 3'
            : null,
      );
    }

    String numbered(int from, int to) =>
        [for (var i = from; i < to; i++) get('/$i')].join();
    for (final one in [
      // More than the core keeps of what comes ahead of its turn (64 KiB).
      Case.text('3000 requests in one write', numbered(0, 3000)),
      // More than it keeps of a body that nobody took yet (256 KiB).
      Case.text(
        'a body of 700,000 bytes',
        post('Content-Length: 700000\r\n', 'b' * 700000),
      ),
      Case.text(
        'chunks of 700,000 bytes',
        post(
          'Transfer-Encoding: chunked\r\n',
          '${'${7000.toRadixString(16)}\r\n${'b' * 7000}\r\n' * 100}'
              '0\r\n\r\n',
        ),
      ),
      Case.text(
        'a head of 200,000 bytes',
        get('/first', 'Host: a\r\n${'X: ${'v' * 996}\r\n' * 200}'),
      ),
      Case.text(
        'a request inside a body',
        post('Content-Length: ${get('/hidden').length}\r\n', get('/hidden')),
      ),
    ]) {
      test(one.name, () async {
        const quiet = Duration(milliseconds: 800);
        judge(await unlimited.compare(one, quiet: quiet));
        judge(await unlimited.compare(one, quiet: quiet, later: true));
        judge(
          await unlimited.compare(
            one,
            quiet: quiet,
            cuts: [for (var i = 60000; i < one.all.length; i += 60000) i],
          ),
        );
      });
    }
  });

  test('the names of the headers come in the order they were sent', () async {
    const names = ['zulu', 'host', 'alpha', 'content-length', 'mike', 'b'];
    final seen = await limited.core.talk([
      latin1.encode(
        'POST /first HTTP/1.1\r\n'
        '${names.map((name) => '$name: 5\r\n').join()}\r\nhello',
      ),
    ]);
    expect(seen.got.single.headers.keys, names);
  });

  // A client takes 1xx for a word before the answer: it waits on, and reads
  // the answer to its next request as the one to this. dart:io sends it and
  // goes on, and so does the core.
  for (final status in [100, 103, 199]) {
    test('a handler that answers $status, on the wire', () async {
      Future<List<String>> lines(Side side, {required bool alone}) async {
        final seen = await side.talk([
          [...latin1.encode(get('/$status')), if (!alone) ...second],
        ], quiet: const Duration(milliseconds: 400));
        expect(seen.closed, !alone, reason: '$seen');
        return [
          for (final head in latin1.decode(seen.wire).split('\r\n\r\n'))
            // Without the reason, which is free text, and in one order.
            (head.split('\r\n')
                  ..first = head.split(' ').take(2).join(' ')
                  ..sort())
                .join('|'),
        ];
      }

      final first = ['HTTP/1.1 $status|x-app: GET', ''];
      for (final side in [limited.io, limited.core]) {
        expect(await lines(side, alone: true), first);
        expect(await lines(side, alone: false), [
          first[0],
          'HTTP/1.1 200|connection: close|content-length: 10'
              '|content-type: text/plain; charset=utf-8|x-app: GET',
          'ok /second',
        ]);
      }
    });
  }

  // Two layers refuse: the parser in Rust, before anything reaches Dart, and
  // the engine, once it has the request (transport_serving.dart). All other
  // cases that are refused with 400 are the parser's.
  test('what the parser of the core leaves to the engine to refuse', () {
    expect(
      {
        for (final MapEntry(:key, :value) in asked.entries)
          if (value.any((verdict) => verdict.isEngineRefusal)) key,
      },
      {
        'length "9007199254740992"',
        'length "9999999999999999"',
        r'coding " \xa0chunked, chunked"',
        'host ":80"',
        'host "a:x"',
        'host "a:99999"',
        'host "a/b"',
        'host "a?b"',
        'host "a#b"',
        'host "a@b"',
        'host "a b"',
        'host "a,b"',
        'host "[::1"',
        'host "1.2.3.256"',
        'host "a..b"',
        r'host "\xe9"',
        r'host "a\\b"',
        'target http://u@b/first',
        'target http://u:p@b/first',
        'length 9007199254740992, not read',
      },
    );
  });

  test('every intended difference is one that a case shows', () {
    // Only where all of them ran, not with `--name`.
    if (ran < cases.where((one) => skipped(one.name) == null).length) return;
    expect(
      intended.map((reason) => reason.name).toSet().difference(used),
      isEmpty,
    );
  });

  tearDownAll(
    () => print(
      '[$ran fixed cases on both engines, ${Side.connections} connections]',
    ),
  );
}
