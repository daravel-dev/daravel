import 'dart:convert';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'php_serialize_reference.dart';

final String _token = 't' * 40;

/// Texts with a length that is below zero or past the end of the input,
/// and where the reader stops: at the first byte the length would count.
final Map<String, (String, int)> badLengths = {
  'a string length below zero': ('s:-1:"";', 6),
  'a string length below zero, with content': ('s:-5:"hello";', 6),
  'a string length of the largest integer': ('s:9223372036854775807:"";', 23),
  'a string length near the largest integer': (
    's:9223372036854775800:"abc";',
    23,
  ),
  'a string length past the end': ('s:9:"abc";', 5),
  'a class-name length below zero': ('O:-1:"A":0:{}', 6),
  'a class-name length of the largest integer': (
    'O:9223372036854775807:"A":0:{}',
    23,
  ),
  'the length of an array key below zero': ('a:1:{s:-1:"";i:1;}', 11),
  'the length of a property name below zero': ('O:1:"A":1:{s:-2:"p";i:1;}', 17),
  'a length below zero inside a session': (
    'a:2:{s:6:"_token";s:40:"$_token";s:4:"cart";s:-1:"";}',
    83,
  ),
};

const List<String> _wrongNumbers = [
  '-1',
  '-5',
  '-0',
  '+3',
  '0',
  '1',
  '7',
  '9223372036854775807',
  '9223372036854775800',
  '9223372036854775808',
  '-9223372036854775808',
  '99999999999999999999',
  '',
];

const List<String> _texts = [
  '',
  'a',
  'café',
  'x;y:{}',
  '"',
  '0',
  '42',
  'name',
  '\u0000*\u0000p',
  'stdClass',
];

const List<String> _doubles = [
  '1.5',
  '-0',
  'NAN',
  'INF',
  '-INF',
  '1.0E+21',
  'x',
  '',
];

/// [right], or one time in four a number that is not it.
String number(Random random, int right) => random.nextInt(4) == 0
    ? _wrongNumbers[random.nextInt(_wrongNumbers.length)]
    : '$right';

String string(Random random) {
  final text = _texts[random.nextInt(_texts.length)];
  return 's:${number(random, utf8.encode(text).length)}:"$text";';
}

/// A key: an int or a string most of the time, any value otherwise.
String key(Random random, int depth) => switch (random.nextInt(8)) {
  < 4 => 'i:${random.nextInt(5)};',
  < 7 => string(random),
  _ => generate(random, depth - 1),
};

/// Text in the shape of a serialized value at most [depth] levels deep,
/// whose lengths and counts are right three times in four.
String generate(Random random, int depth) {
  switch (random.nextInt(depth <= 0 ? 7 : 12)) {
    case 0:
      return 'N;';
    case 1:
      return 'b:${random.nextInt(3)};';
    case 2:
      return 'i:${number(random, random.nextInt(2001) - 1000)};';
    case 3:
      return 'd:${_doubles[random.nextInt(_doubles.length)]};';
    case 4 || 5:
      return string(random);
    case 6:
      return const ['r:1;', 'R:1;', 'C:1:"A":0:{}', 'E:1:"A";'][random.nextInt(
        4,
      )];
    case 7 || 8 || 9:
      final count = random.nextInt(4);
      return 'a:${number(random, count)}:{${[for (var i = 0; i < count; i++) '${key(random, depth)}${generate(random, depth - 1)}'].join()}}';
    default:
      final count = random.nextInt(3);
      final className = _texts[random.nextInt(_texts.length)];
      return 'O:${number(random, utf8.encode(className).length)}:'
          '"$className":${number(random, count)}:{${[for (var i = 0; i < count; i++) '${key(random, depth)}${generate(random, depth - 1)}'].join()}}';
  }
}

const String _alphabet = '-+0123456789:;"{}NbidsaOCrRE.';

/// [text] with up to three characters replaced, removed or added, or cut
/// short.
String damaged(Random random, String text) {
  var result = text;
  for (var edits = 1 + random.nextInt(3); edits > 0; edits--) {
    if (result.isEmpty) {
      break;
    }
    final at = random.nextInt(result.length);
    final other = _alphabet[random.nextInt(_alphabet.length)];
    result = switch (random.nextInt(4)) {
      0 => result.replaceRange(at, at + 1, other),
      1 => result.replaceRange(at, at + 1, ''),
      2 => result.replaceRange(at, at, other),
      _ => result.substring(0, at),
    };
  }
  return result;
}

void main() {
  group('a length below zero or past the end of the input', () {
    final crypt = Encrypter.fromAppKey(Encrypter.generateKey());

    for (final MapEntry(key: name, value: (text, offset))
        in badLengths.entries) {
      test('is a FormatException: $name', () {
        expect(
          () => phpUnserialize(text),
          throwsA(
            isA<FormatException>()
                .having((e) => e.message, 'message', 'String runs past the end')
                .having((e) => e.offset, 'offset', offset),
          ),
        );
      });

      test('is a DecryptException from Crypt.decrypt: $name', () async {
        final payload = await crypt.encryptString(text);
        await expectLater(
          crypt.decrypt<Object?>(payload),
          throwsA(
            isA<DecryptException>().having(
              (e) => e.message,
              'message',
              'Decrypted value is not readable: String runs past the end',
            ),
          ),
        );
      });
    }

    test('a signed length that fits and a count below zero are read; a '
        'count past the entries and a length that is no integer are '
        'FormatExceptions', () {
      expect(phpUnserialize('s:-0:"";'), '');
      expect(phpUnserialize('s:+1:"a";'), 'a');
      expect(phpUnserialize('a:-1:{}'), <Object?>[]);
      expect(phpUnserialize('O:1:"A":-3:{}'), const PhpObject('A', {}));
      expect(() => phpUnserialize('a:999999999:{'), throwsFormatException);
      expect(
        () => phpUnserialize('s:9223372036854775808:"";'),
        throwsFormatException,
      );
    });
  });

  group('whatever the text, phpUnserialize returns a value or throws '
      'FormatException', () {
    test('220,000 generated texts, half of them damaged, each also read by '
        'the reference', () {
      final random = Random(1024);
      var values = 0;
      var formatErrors = 0;
      var lengthsRefused = 0;
      for (var i = 0; i < 220000; i++) {
        var text = generate(random, 4);
        if (random.nextBool()) {
          text = damaged(random, text);
        }

        // Anything but a value or a FormatException fails the test here.
        String outcome;
        try {
          outcome = 'value ${describe(phpUnserialize(text))}';
          values++;
        } on FormatException catch (error) {
          outcome = 'FormatException ${error.message} at ${error.offset}';
          formatErrors++;
          if (error.message == 'String runs past the end') {
            lengthsRefused++;
          }
        }

        // The reference gives the same value, or the same FormatException
        // at the same offset.
        String expected;
        try {
          expected = 'value ${describe(referenceUnserialize(text))}';
        } on FormatException catch (error) {
          expected = 'FormatException ${error.message} at ${error.offset}';
        }
        if (outcome != expected) {
          fail('$text\n  read as: $outcome\n expected: $expected');
        }
      }
      expect(values + formatErrors, 220000);
      // Each kind of outcome was met thousands of times, a length below
      // zero or past the end among them.
      expect(values, greaterThan(20000));
      expect(formatErrors, greaterThan(20000));
      expect(lengthsRefused, greaterThan(2000));
    });
  });
}
