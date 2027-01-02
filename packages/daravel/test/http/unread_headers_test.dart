import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// [fields] as a native engine writes them down, behind [from] other bytes.
Uint8List _written(List<(String, String)> fields, {int from = 0}) {
  final out = BytesBuilder()..add(List.filled(from, 0xAA));
  for (final (name, value) in fields) {
    final lengths = ByteData(8)
      ..setUint32(0, name.length, Endian.little)
      ..setUint32(4, value.length, Endian.little);
    out
      ..add(lengths.buffer.asUint8List())
      ..add(name.codeUnits)
      ..add(value.codeUnits);
  }
  return (out..add(const [0xBB, 0xBB])).toBytes();
}

Headers _unread(List<(String, String)> fields) =>
    Headers.unread(_written(fields), from: 0, count: fields.length);

/// The same, read at once.
Headers _read(List<(String, String)> fields) {
  final headers = Headers();
  for (final (name, value) in fields) {
    headers.add(name, value);
  }
  return headers;
}

/// Fields that are read when somebody asks for them ([Headers.unread]):
/// nothing may tell them from fields that were read as they came.
void main() {
  const names = [
    'host', 'Host', 'HOST', 'cookie', 'Cookie', 'x-forwarded-for', //
    'X-Forwarded-For', 'x-forwarded-by', 'accept', 'expect', 'accept-language',
    'content-type', 'Content-Type', 'x', 'X', r"!#$%&'*+-.^_`|~0", 'a^b',
    'a~b',
    'ai',
    'k',
    'xi',
    'cookie2',
    'sec-fetch-dest',
    'sec-fetch-mode',
    'keep-alive',
  ];
  // Not a header name each, or one in letters that become ASCII.
  const asked = [
    ...names,
    '', ' ', 'host ', 'h\u00f6st', '\u212A', 'coo\u212Aie', //
    '\u212Aeep-alive', 'a\u007eb', 'A^B', 'A\u001Eb', 'traceparent', 'hos',
    '\u0130', 'x\u0130', 'x\u0000', '\u{1F600}',
  ];
  const values = [
    '', 'a', 'a, b', 'a,b', 'text/html; charset=utf-8', '\t', 'a\tb', //
    '\u0080', '\u00ff', 'caf\u00e9', '=', 'Host: x', 'a=1; b=2', '1', '01',
  ];

  Object? seen(Object? Function() ask) {
    try {
      return ask();
    } on Object catch (error) {
      return '${error.runtimeType} $error';
    }
  }

  List<Object?> pairs(Headers headers) {
    final out = <Object?>[];
    headers.forEachList((name, values) => out.add([name, List.of(values)]));
    return out;
  }

  test('thousands of requests, asked and changed in any order', () {
    final random = Random(9110);
    T one<T>(List<T> of) => of[random.nextInt(of.length)];
    var untouched = 0;
    for (var round = 0; round < 20000; round++) {
      final fields = [
        for (var n = random.nextInt(9); n > 0; n--) (one(names), one(values)),
      ];
      // Copies are gone on with too, and what they came from.
      final both = [(_unread(fields), _read(fields))];
      final story = ['$fields'];
      for (var step = random.nextInt(8); step >= 0; step--) {
        final at = random.nextInt(both.length);
        final (lazy, eager) = both[at];
        final name = one(asked);
        final value = one([...values, 'a\r\nb', '\u0000', '\u0416']);
        final (String what, Object? Function(Headers) ask) = switch (random
            .nextInt(20)) {
          0 || 1 => ('[$name]', (h) => h[name]),
          2 || 3 => ('first $name', (h) => h.first(name)),
          4 || 5 => ('all $name', (h) => h.all(name)),
          6 || 7 => ('has $name', (h) => h.has(name)),
          8 => ('valuesOf $name', (h) => h.valuesOf(name)),
          9 => ('contentType', (h) => h.contentType),
          10 => ('isEmpty', (h) => h.isEmpty),
          11 => ('names', (h) => h.names.toList()),
          12 => ('text', (h) => '$h ${h.toLogValue()}'),
          13 => ('single', (h) => h.toSingleValueMap()),
          14 => ('set $name $value', (h) => h.set(name, value)),
          15 => ('add $name $value', (h) => h.add(name, value)),
          16 => ('remove $name', (h) => h.remove(name)),
          17 => (
            'entries',
            (h) => [
              for (final MapEntry(:key, :value) in h.entries)
                [key, List.of(value)],
            ],
          ),
          18 => (
            'a handed out list',
            (h) {
              for (final MapEntry(:value) in h.entries) {
                value.add('late');
                break;
              }
              return h.isChecked;
            },
          ),
          _ => ('copy', (h) => null),
        };
        story.add('$at: $what');
        if (what == 'copy') {
          both.add((lazy.copy(), eager.copy()));
          continue;
        }
        expect(seen(() => ask(lazy)), seen(() => ask(eager)), reason: '$story');
      }
      for (final (lazy, eager) in both) {
        if (lazy.unreadLength > 0) untouched++;
        expect(lazy.isChecked, eager.isChecked, reason: '$story');
        expect(pairs(lazy), pairs(eager), reason: '$story');
      }
    }
    // Asking for one field reads no other.
    expect(untouched, greaterThan(2000));
  });

  test('every name of the framework\'s own, there or not', () {
    const all = [
      'host', 'connection', 'cookie', 'accept', 'content-type', //
      'content-length', 'transfer-encoding', 'x-forwarded-for', 'forwarded',
      'x-forwarded-host', 'x-forwarded-port', 'x-forwarded-proto', 'origin',
      'x-forwarded-prefix', 'traceparent', 'tracestate', 'x-request-id',
      'authorization', 'if-none-match', 'accept-encoding', 'x-csrf-token',
      'x-xsrf-token', 'x-requested-with', 'x-http-method-override', 'range',
    ];
    for (var there = 0; there < all.length; there++) {
      final fields = [
        for (var i = 0; i < all.length; i++)
          if (i != there) (all[i].toUpperCase(), 'v$i'),
      ];
      final headers = _unread(fields);
      for (var i = 0; i < all.length; i++) {
        expect(headers.all(all[i]), i == there ? isEmpty : ['v$i']);
      }
      expect(_unread([(all[there], 'x')]).all(all[there]), ['x']);
      expect(headers.unreadLength, greaterThan(0));
    }
  });

  test('letters past ASCII whose lower case is ASCII', () {
    for (final fields in [
      [('xi', '')],
      [('a', 'b'), ('xi', '')],
    ]) {
      for (final name in ['x\u0130', 'xi\u0130', '\u0130', '\u212A']) {
        expect(_unread(fields).all(name), _read(fields).all(name));
      }
    }
  });

  test('a name and a value of any length', () {
    final long = 'x-${'n' * 300}';
    final value = 'v' * 70000;
    final fields = [(long, value), ('a', value), ('host', 'b')];
    for (final name in [long, 'a', 'host']) {
      final headers = Headers.unread(
        _written(fields),
        from: 0,
        count: fields.length,
      );
      expect(headers.first(name), name == 'host' ? 'b' : value);
      expect(headers.has(long.substring(0, long.length - 256)), isFalse);
    }
  });

  test('of a buffer that is written over', () {
    final fields = [('Host', 'a.test'), ('x-a', '1'), ('X-A', '2')];
    final buffer = _written(fields, from: 5);
    final one = Headers.unread(buffer, from: 5, count: 3);
    final all = Headers.unread(buffer, from: 5, count: 3);
    expect(one.unreadLength, buffer.length - 7);
    buffer.fillRange(0, buffer.length, 0x7A);
    expect(one.all('x-a'), ['1', '2']);
    expect(all.toSingleValueMap(), {'host': 'a.test', 'x-a': '1, 2'});
  });

  test('the limits count what reading them counts', () {
    final random = Random(431);
    for (var round = 0; round < 2000; round++) {
      final fields = [
        for (var n = random.nextInt(6); n > 0; n--)
          (names[random.nextInt(names.length)], 'v' * random.nextInt(300)),
      ];
      final sizes = [for (final (name, value) in fields) (name + value).length];
      final size = sizes.fold(0, (a, b) => a + b);
      final largest = sizes.fold(0, max);
      final headers = _unread(fields);
      bool within({int? total, int? line, int? count}) =>
          headers.isUnreadWithin(
            requestLine: 7,
            total: total,
            line: line,
            count: count,
          );
      expect(within(), isTrue);
      expect(within(total: size + 7, line: largest), isTrue);
      expect(within(count: fields.length), isTrue);
      expect(within(total: size + 6), isFalse);
      expect(within(line: largest - 1), isFalse);
      expect(within(count: fields.length - 1), isFalse);
      headers.names;
      expect(within(), isFalse, reason: 'read, and maybe changed');
    }
    // Lengths past 16 bits.
    final long = _unread([('a', 'v' * 70000), ('b', 'w')]);
    expect(long.first('a'), hasLength(70000));
    expect(long.first('b'), 'w');
  });
}
