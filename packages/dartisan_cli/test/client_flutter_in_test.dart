import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/src/client_runtime.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// The generated client checks `in` and `not_in` before it sends: it must
/// say what the server says, for a switch that is on (`in:1`) and for a
/// number with a point too.
void main() {
  const lists = ['1,0', 'true', '1000,2', '"",x'];
  // As JSON, which the script of the client reads into the same values.
  const values = <Object?>[
    true, false, 1, 0, '1', '0', 'true', 'false', 1.0, 2.0, 2.5, 1e3, //
    'x', 'y',
  ];

  test('in and not_in of the client answer as those of the server', () async {
    final source = clientRuntimeSource;
    final start = source.indexOf('/// One server validation rule');
    expect(start, greaterThan(0));
    final dir = Directory.systemTemp.createTempSync('client_in');
    addTearDown(() => deleteTempDirectory(dir));
    // The validation part sizes an `http.MultipartFile`: a stand-in.
    File(p.join(dir.path, 'http.dart'))
        .writeAsStringSync('class MultipartFile { int get length => 0; }\n');
    String literal(Object? value) => value is String ? "'$value'" : '$value';
    List<Object?> listed(String list) =>
        (RuleParser.parse('in:$list').single as InRule).values;
    final script = File(p.join(dir.path, 'main.dart'))
      ..writeAsStringSync('''
import 'dart:convert';

import 'http.dart' as http;

${source.substring(start)}

void main() {
  final values = <Object?>[${values.map(literal).join(', ')}];
  print(jsonEncode([
    for (final list in <List<Object?>>[
      ${lists.map((list) => '[${listed(list).map(literal).join(', ')}]').join(',\n      ')},
    ])
      for (final negate in [false, true])
        for (final value in values)
          Check.oneOf('no', list, negate: negate).apply(value, const {}) == null,
  ]));
}
''');
    final result = await Process.run(Platform.resolvedExecutable, [
      script.path,
    ]);
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    final ofClient = (jsonDecode('${result.stdout}'.trim()) as List)
        .cast<bool>()
        .iterator;
    for (final list in lists) {
      for (final rule in ['in', 'not_in']) {
        for (final value in values) {
          final errors = await Validator(
            {'a': value},
            {'a': '$rule:$list'},
          ).run();
          expect(ofClient.moveNext(), isTrue);
          expect(
            ofClient.current,
            errors.isEmpty,
            reason: '$rule:$list, ${literal(value)}',
          );
        }
      }
    }
    expect(ofClient.moveNext(), isFalse);
  });
}
