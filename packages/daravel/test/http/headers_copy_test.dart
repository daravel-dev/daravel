import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// [Headers] as one would write them without sharing anything.
final class _Model {
  _Model(this.values);

  final Map<String, List<String>> values;

  _Model copy() => _Model({
    for (final MapEntry(:key, :value) in values.entries) key: [...value],
  });
}

void main() {
  test('copies share nothing that shows, whatever is done to them', () {
    final random = Random(1331);
    const few = ['a', 'B', 'content-type', 'Set-Cookie', 'x-1'];
    // Past sixteen names they are kept in another way.
    final many = [
      ...few,
      for (var i = 2; i < 25; i++) i.isOdd ? 'x-$i' : 'Y$i',
    ];
    for (var round = 0; round < 500; round++) {
      final names = round.isEven ? few : many;
      final initial = {
        // On the edge from the start, or past it.
        if (round % 4 == 1)
          for (final name in names.take(14 + round % 5))
            name.toLowerCase(): '0',
      };
      final all = <(Headers, _Model)>[
        (
          Headers(initial),
          _Model({
            for (final key in initial.keys) key: ['0'],
          }),
        ),
      ];
      for (var step = 0; step < 40; step++) {
        final (headers, model) = all[random.nextInt(all.length)];
        final name = names[random.nextInt(names.length)];
        final key = name.toLowerCase();
        final value = 'v$step';
        switch (random.nextInt(8)) {
          case 0:
            headers.set(name, value);
            model.values[key] = [value];
          case 1 || 2:
            headers.add(name, value);
            (model.values[key] ??= []).add(value);
          case 3:
            headers.remove(name);
            model.values.remove(key);
          case 4 || 5:
            all.add((headers.copy(), model.copy()));
          case 6:
            // The lists of `entries` have always been the headers' own.
            for (final entry in headers.entries) {
              if (entry.key == key) {
                entry.value.add(value);
                model.values[key]!.add(value);
              }
            }
          case _:
            expect(headers.first(name), model.values[key]?.first);
            expect(headers.all(name), model.values[key] ?? isEmpty);
            expect(headers.has(name), model.values.containsKey(key));
        }
        for (final (headers, model) in all) {
          expect('$headers', '${model.values}', reason: 'round $round');
          expect(headers.names, model.values.keys, reason: 'round $round');
          expect(headers.isEmpty, model.values.isEmpty);
        }
      }
    }
  });

  test('a header set where it is absent, among few and among many', () {
    for (var count = 0; count < 40; count++) {
      final headers = Headers();
      for (var i = 0; i < count; i++) {
        expect(headers.setOwnIfAbsent('x-$i', '$i'), isTrue);
      }
      for (var i = 0; i < count; i++) {
        expect(headers.setOwnIfAbsent('x-$i', 'another'), isFalse);
        expect(headers['x-$i'], '$i');
      }
      expect(headers.setOwnIfAbsent('last', 'one'), isTrue);
      expect(headers.names, [for (var i = 0; i < count; i++) 'x-$i', 'last']);
    }
    // Of a request: these are in a map.
    final asked = Headers.unread(Uint8List(0), from: 0, count: 0)
      ..set('accept', 'a/b');
    expect(asked.setOwnIfAbsent('accept', 'c/d'), isFalse);
    for (final headers in [Headers(), asked]) {
      expect(
        () => headers.setOwnIfAbsent('x-own', 'a\r\nb: c'),
        throwsA(isA<AssertionError>()),
      );
    }
    expect(asked.setOwnIfAbsent('x-new', 'e'), isTrue);
    expect([asked['accept'], asked['x-new']], ['a/b', 'e']);
  });

  test('a list kept from entries does not reach a copy made later', () {
    final headers = Headers({'vary': 'Origin'});
    final kept = headers.entries.single.value;
    final copy = headers.copy();
    kept.add('Accept');
    expect(headers.all('vary'), ['Origin', 'Accept']);
    expect(copy.all('vary'), ['Origin']);
  });

  test('a list kept from toLogValue reaches neither the headers nor a '
      'copy, made earlier or later', () {
    final headers = Headers({
      'vary': ['Origin', 'Accept'],
    });
    final earlier = headers.copy();
    final logged = headers.toLogValue()! as Map<String, Object?>;
    final later = headers.copy();
    (logged['vary']! as List<String>).add('Cookie');
    for (final each in [headers, earlier, later]) {
      expect(each.all('vary'), ['Origin', 'Accept']);
    }
  });

  test('a value put into a list of entries is checked before it is sent', () {
    for (final copied in [false, true]) {
      final headers = Headers({'x-a': 'fine'});
      headers.entries.single.value.add('bad\r\nx-b: 1');
      final response = Response(headers: copied ? headers.copy() : headers);
      expect(
        () => response.toTransport(head: false, close: false),
        throwsArgumentError,
      );
      expect(
        () => response
            .withHeader('x-c', '1')
            .toTransport(head: false, close: false),
        throwsArgumentError,
      );
    }
  });

  test('what a transport does to its headers leaves the response alone', () {
    // Also where a value is not of ASCII, whose headers are made anew.
    for (final name in ['a', '\u00e9']) {
      final response = Response.text(
        'hi',
        headers: {'content-length': '9', 'x-name': name},
      );
      final wire = response.toTransport(head: false, close: false);
      expect(wire.headers.has('content-length'), isFalse);
      expect(wire.headers.names, ['x-name', 'content-type']);
      wire.headers
        ..add('content-type', 'x')
        ..set('x-more', '1');
      expect(response.headers.all('content-type'), [
        'text/plain; charset=utf-8',
      ]);
      expect(response.headers.has('x-more'), isFalse);
      expect(response.headers.first('content-length'), '9');
      expect(response.headers['x-name'], name);
    }
  });
}
