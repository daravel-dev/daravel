import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// W3C Trace Context: `traceparent` per Level 1
/// (https://www.w3.org/TR/trace-context-1/), `tracestate` keys per Level
/// 2, a superset of Level 1's. The vectors come from the specification's
/// examples and from the test suite of w3c/trace-context (`test/test.py`).
void main() {
  const traceId = '12345678901234567890123456789012';
  const parentId = '1234567890123456';
  const valid = '00-$traceId-$parentId-01';

  TraceContext? parse(List<String> traceparent, [List<String>? tracestate]) =>
      TraceContext.fromHeaders(
        Headers(<String, Object>{
          'traceparent': traceparent,
          'tracestate': ?tracestate,
        }),
      );

  group('traceparent', () {
    test('the specification example', () {
      final context = TraceContext.parse(
        '00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01',
      )!;
      expect(context.traceId, '4bf92f3577b34da6a3ce929d0e0e4736');
      expect(context.parentId, '00f067aa0ba902b7');
      expect(context.traceFlags, 1);
      expect(context.sampled, isTrue);
      expect(context.traceState, isNull);
    });

    test('flags: only the sampled bit, the one flag version 00 defines', () {
      expect(TraceContext.parse('00-$traceId-$parentId-00')!.sampled, isFalse);
      final other = TraceContext.parse('00-$traceId-$parentId-fe')!;
      expect(other.traceFlags, 0);
      expect(other.sampled, isFalse);
      final both = TraceContext.parse('00-$traceId-$parentId-ff')!;
      expect(both.traceFlags, 1);
      expect(both.sampled, isTrue);
      expect(TraceContext.parse('00-$traceId-$parentId-03')!.sampled, isTrue);
      // A later version: only the flags version 00 defines.
      expect(TraceContext.parse('cc-$traceId-$parentId-ff')!.traceFlags, 1);
      expect(TraceContext.parse('cc-$traceId-$parentId-fe')!.traceFlags, 0);
    });

    test('the server has a span of its own: 16 lowercase hex characters, '
        'not all zero, not the caller\'s, new for every request', () {
      final spans = <String>{};
      for (var i = 0; i < 200; i++) {
        final context = TraceContext.parse(valid)!;
        expect(context.spanId, matches(RegExp(r'^[0-9a-f]{16}$')));
        expect(context.spanId, isNot('0000000000000000'));
        expect(context.spanId, isNot(parentId));
        spans.add(context.spanId);
      }
      expect(spans, hasLength(200));
    });

    test('valid vectors are accepted', () {
      for (final value in <String>[
        valid,
        // A future version: the 00 fields are read, the rest ignored.
        'cc-$traceId-$parentId-01',
        'cc-$traceId-$parentId-01-what-the-future-will-be-like',
        // Optional whitespace around the value.
        ' $valid',
        '\t$valid',
        '$valid ',
        '$valid\t',
        '\t $valid \t',
      ]) {
        final context = TraceContext.parse(value);
        expect(context, isNotNull, reason: value);
        expect(context!.traceId, traceId, reason: value);
        expect(context.parentId, parentId, reason: value);
      }
    });

    test('invalid vectors are ignored', () {
      for (final value in <String>[
        '',
        // Version 00 has exactly four fields.
        '$valid.',
        '$valid-what-the-future-will-be-like',
        // A future version still needs a dash after the flags.
        'cc-$traceId-$parentId-01.what-the-future-will-be-like',
        // Version ff is forbidden.
        'ff-$traceId-$parentId-01',
        '.0-$traceId-$parentId-01',
        '0.-$traceId-$parentId-01',
        '000-$traceId-$parentId-01',
        '0000-$traceId-$parentId-01',
        '0-$traceId-$parentId-01',
        // Upper case is not HEXDIGLC.
        'AA-$traceId-$parentId-01',
        '00-00000000000000000000000000000000-$parentId-01',
        '00-.2345678901234567890123456789012-$parentId-01',
        '00-1234567890123456789012345678901.-$parentId-01',
        '00-123456789012345678901234567890123-$parentId-01',
        '00-1234567890123456789012345678901-$parentId-01',
        '00-4BF92F3577B34DA6A3CE929D0E0E4736-$parentId-01',
        '00-$traceId-0000000000000000-01',
        '00-$traceId-.234567890123456-01',
        '00-$traceId-123456789012345.-01',
        '00-$traceId-12345678901234567-01',
        '00-$traceId-123456789012345-01',
        '00-$traceId-00F067AA0BA902B7-01',
        '00-$traceId-$parentId-.0',
        '00-$traceId-$parentId-0.',
        '00-$traceId-$parentId-001',
        '00-$traceId-$parentId-1',
        '00-$traceId-$parentId-0A',
        // A future version shorter than 55 characters.
        'cc-$traceId-$parentId-1',
        // Other separators, a list.
        '00_${traceId}_${parentId}_01',
        '$valid,$valid',
        // Whitespace inside, control characters.
        '00- $traceId-$parentId-01',
        '$valid\r\n',
      ]) {
        expect(TraceContext.parse(value), isNull, reason: value);
      }
    });

    test('missing, or sent twice, it is ignored', () {
      expect(TraceContext.fromHeaders(Headers()), isNull);
      expect(parse([valid]), isNotNull);
      expect(
        parse([
          '00-12345678901234567890123456789011-$parentId-01',
          '00-12345678901234567890123456789012-$parentId-01',
        ]),
        isNull,
      );
      expect(parse([valid, valid]), isNull);
    });
  });

  group('tracestate', () {
    test('kept as an opaque string, next to a valid traceparent', () {
      final context = parse([valid], ['foo=1,bar=2'])!;
      expect(context.traceState, 'foo=1,bar=2');
    });

    test('ignored without a valid traceparent', () {
      expect(parse(['00-$traceId-$parentId-0.'], ['foo=1']), isNull);
    });

    test('an invalid tracestate leaves the traceparent', () {
      final context = parse([valid], ['foo=bar=baz'])!;
      expect(context.traceId, traceId);
      expect(context.traceState, isNull);
    });

    test('several headers are one list, in order; empty ones are allowed', () {
      expect(
        parse([valid], ['foo=1,bar=2', 'rojo=1,congo=2', 'baz=3'])!.traceState,
        'foo=1,bar=2,rojo=1,congo=2,baz=3',
      );
      expect(parse([valid], [''])!.traceState, isNull);
      expect(parse([valid], ['foo=1', ''])!.traceState, 'foo=1');
      expect(parse([valid], ['', 'foo=1'])!.traceState, 'foo=1');
    });

    test('whitespace around members is dropped', () {
      expect(
        parse([valid], ['foo=1 \t , \t bar=2, \t baz=3'])!.traceState,
        'foo=1,bar=2,baz=3',
      );
      expect(
        parse([valid], ['foo=1\t \t,\t \tbar=2,\t \tbaz=3'])!.traceState,
        'foo=1,bar=2,baz=3',
      );
      for (final value in [' foo=1', '\tfoo=1', 'foo=1 ', 'foo=1\t']) {
        expect(parse([valid], [value])!.traceState, 'foo=1', reason: value);
      }
    });

    test('valid values', () {
      const simpleKey = 'abcdefghijklmnopqrstuvwxyz0123456789_-*/';
      final value = String.fromCharCodes([
        for (var c = 0x20; c <= 0x2b; c++) c,
        for (var c = 0x2d; c <= 0x3c; c++) c,
        for (var c = 0x3e; c <= 0x7e; c++) c,
      ]);
      for (final state in <String>[
        'foo=1',
        '$simpleKey=$value',
        '$simpleKey@a-z0-9_-*/=$value',
        'congo=t61rcWkgMzE,rojo=00f067aa0ba902b7',
        '${'z' * 256}=1',
        '${'t' * 241}@${'v' * 14}=1',
        '0tenant@vendor=1',
        // Level 2's keys, a superset of Level 1's (the w3c test suite).
        'foo@=1,bar=2',
        'foo@@bar=1,bar=2',
        'foo@bar@baz=1,bar=2',
        '${'t' * 242}@v=1',
        't@${'v' * 15}=1',
        '1foo=1',
        'foo@1bar=1',
        '${'1' * 256}=1',
        // Duplicate keys: kept as they are (the test suite allows it).
        'foo=1,foo=2',
        // A value of 256 characters, spaces inside.
        'foo=${'a' * 127} ${'b' * 128}',
        // 32 members.
        [for (var i = 1; i <= 32; i++) 'k$i=$i'].join(','),
        // Empty members do not count.
        [for (var i = 1; i <= 32; i++) 'k$i=$i', '', ' '].join(','),
        // 512 characters.
        'a=${'x' * 255},b=${'y' * 252}',
      ]) {
        expect(TraceContext.isValidTraceState(state), isTrue, reason: state);
      }
      expect('a=${'x' * 255},b=${'y' * 252}'.length, 512);
    });

    test('invalid values', () {
      for (final state in <String>[
        'foo =1',
        'FOO=1',
        'foo.bar=1',
        '@foo=1,bar=2',
        'foo=bar=baz',
        'foo=,bar=3',
        'foo',
        '=1',
        'foo=1;bar=2',
        '${'z' * 257}=1',
        // A key starts with a lowercase letter or a digit.
        '_foo=1',
        '*foo=1',
        'Foo@bar=1',
        // A value of 257 characters, a trailing space, a tab, non-ASCII.
        'foo=${'a' * 257}',
        'foo=a\tb',
        'foo=é',
        // 33 members.
        [for (var i = 1; i <= 33; i++) 'k$i=$i'].join(','),
        // 513 characters.
        'a=${'x' * 255},b=${'y' * 253}',
        'foo=1\r\nbar=2',
      ]) {
        expect(TraceContext.isValidTraceState(state), isFalse, reason: state);
      }
    });

    test('the w3c test suite\'s cases of Level 2 keys', () {
      expect(parse([valid], ['foo@=1,bar=2'])!.traceState, 'foo@=1,bar=2');
      expect(
        parse([valid], ['foo@@bar=1,bar=2'])!.traceState,
        'foo@@bar=1,bar=2',
      );
      expect(
        parse([valid], ['foo@bar@baz=1,bar=2'])!.traceState,
        'foo@bar@baz=1,bar=2',
      );
      expect(
        parse([valid], ['foo=1', '${'t' * 242}@v=1'])!.traceState,
        'foo=1,${'t' * 242}@v=1',
      );
      expect(
        parse([valid], ['foo=1', 't@${'v' * 15}=1'])!.traceState,
        'foo=1,t@${'v' * 15}=1',
      );
      expect(parse([valid], ['1foo=1'])!.traceState, '1foo=1');
      expect(parse([valid], ['@foo=1,bar=2'])!.traceState, isNull);
      expect(parse([valid], ['foo=1${',' * 40}'])!.traceState, 'foo=1');
      expect(parse([valid], ['foo= x'])!.traceState, 'foo= x');
    });

    test('over 512 characters the whole list is dropped, not truncated', () {
      final long = 'a=${'x' * 255},b=${'y' * 253}';
      expect(parse([valid], [long])!.traceState, isNull);
      expect(parse([valid], ['c=1', long])!.traceState, isNull);
    });

    test('33 members over several headers are refused', () {
      final members = [for (var i = 1; i <= 33; i++) 'bar$i=$i'];
      expect(
        parse(
          [valid],
          [
            members.sublist(0, 10).join(','),
            members.sublist(10, 20).join(','),
            members.sublist(20, 30).join(','),
            members.sublist(30).join(','),
          ],
        )!.traceState,
        isNull,
      );
      expect(
        parse(
          [valid],
          [members.sublist(0, 10).join(','), members.sublist(10, 32).join(',')],
        )!.traceState,
        members.sublist(0, 32).join(','),
      );
    });
  });
}
