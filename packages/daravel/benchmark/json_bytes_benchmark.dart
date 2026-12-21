// The JSON body of a response, straight to bytes (#444, #750) against the
// text first and then `utf8.encode`, for a few body shapes. Measure in AOT,
// on cores nothing else uses:
//
//   dart compile exe benchmark/json_bytes_benchmark.dart -o /tmp/json_bytes
//   taskset -c 2 /tmp/json_bytes
//
// Each line gives microseconds per body, the old way then the new one.
// The text of phpCompatible comes from the same writer
// (`Response.encodePhpJson`), so its first column is what the string and
// `utf8.encode` add, not the encoder from before #444.
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';

void main() {
  final shapes = <String, (Object?, int)>{
    '1 KB map': (
      {
        for (var i = 0; i < 20; i++) 'field_$i': 'value /$i with some text',
        'count': 12,
        'ratio': 1.5,
      },
      200000,
    ),
    '100 rows': (
      [
        for (var i = 0; i < 100; i++)
          {
            'id': i,
            'name': 'User number $i',
            'email': 'user$i@example.com',
            'url': 'https://example.com/users/$i',
            'score': i * 1.25,
            'active': i.isEven,
          },
      ],
      20000,
    ),
    '50 rows of 2 KB ASCII': (
      [
        for (var i = 0; i < 50; i++) {'body': 'lorem ipsum ' * 170},
      ],
      5000,
    ),
    '50 rows of 2,000 CJK characters': (
      [
        for (var i = 0; i < 50; i++)
          {
            'body': String.fromCharCodes([0x4E2D, 0x6587]) * 1000,
          },
      ],
      2000,
    ),
    'one 1 MiB string': ('abcdefgh' * 131072, 300),
  };
  stdout.writeln('| body | path | text + utf8.encode | straight to bytes |');
  stdout.writeln('| --- | --- | --: | --: |');
  for (final MapEntry(key: name, value: (value, runs)) in shapes.entries) {
    _row(
      name,
      'Response.json',
      () => utf8.encode(Response.encodeJson(value)),
      () => (Response.json(value).body as BytesBody).bytes,
      runs,
    );
    _row(
      name,
      'phpCompatible',
      () => utf8.encode(Response.encodePhpJson(value)),
      () => (Response.json(value, phpCompatible: true).body as BytesBody).bytes,
      runs,
    );
  }
}

void _row(
  String name,
  String path,
  List<int> Function() before,
  List<int> Function() after,
  int runs,
) {
  final a = _microseconds(before, runs);
  final b = _microseconds(after, runs);
  final change = ((b / a - 1) * 100).round();
  stdout.writeln(
    '| $name | $path | ${a.toStringAsFixed(2)} µs '
    '| ${b.toStringAsFixed(2)} µs ($change%) |',
  );
}

/// Microseconds per call of [body] over [runs] calls, after a tenth of
/// that as warm-up.
double _microseconds(List<int> Function() body, int runs) {
  var sink = 0;
  for (var i = 0; i < runs ~/ 10; i++) {
    sink ^= body().length;
  }
  final stopwatch = Stopwatch()..start();
  for (var i = 0; i < runs; i++) {
    sink ^= body().length;
  }
  final elapsed = stopwatch.elapsedMicroseconds / runs;
  if (sink == -1) {
    stdout.writeln(sink); // keeps the results alive
  }
  return elapsed;
}
