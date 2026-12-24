import 'dart:io';

import 'models.dart';

/// Tests of tool/models.dart, run in CI: `dart run tool/models_selftest.dart`
/// (a plain program, as the workspace root has no `package:test`). The
/// packages and models it makes are in a temporary directory.
void main() {
  final root = Directory.systemTemp.createTempSync('models_selftest_');
  try {
    _tests(root.path);
  } finally {
    root.deleteSync(recursive: true);
  }
  if (_failures > 0) {
    stderr.writeln('$_failures failed.');
    exitCode = 1;
  }
}

int _failures = 0;

void check(String name, Object? actual, Object? expected) {
  if ('$actual' == '$expected') {
    stdout.writeln('ok   $name');
  } else {
    _failures++;
    stderr.writeln('FAIL $name\n  expected: $expected\n  actual:   $actual');
  }
}

const _path = 'packages/shop/lib/src/till.dart';

const _source = r"""
import 'dart:async';

/// The till.
final class Till {
  Till(this.open);
  Till.closed() : open = false;

  bool open;
  static const int most = 3;

  int get count => _count;
  set count(int value) => _count = value;
  int _count = 0;

  // Takes one.
  @override
  bool take(int now, {int wanted = 1}) {
    if (now >= 10 || !open) {
      return false; // too late
    }
    _count += wanted;
    return true;
  }

  static final String _script = '''
if redis.call('GET', KEYS[1]) == ARGV[1] then
  redis.call('DEL', KEYS[1])
end
''';

  void work(String job) {
    print('begin $job');
    if (take(1)) {
      print('taken');
    }
    unawaited(Future.value());
  }
}

enum Coin {
  one;

  int get worth => 1;
}

mixin Bell {
  void ring() => print('ring');
}

extension Change on int {
  int half() => this ~/ 2;
}

void sell(Till till) => till.take(1);
const int price = 5;
""";

const _stamps =
    '''
# What the steps stand for.

$_path
  - Till.take: Till.Take
  - Till._script: Till.Take Till.Drop
  - Till.work/take: Till.Drop
  - Till.count: Till.Take
  - Till.new: Till.Init
  - Till.closed: Till.Init
  - Till.most: Till.Take
  - Coin.worth: Till.Take
  - Bell.ring: Till.Take
  - Change.half: Till.Take
  - sell: Till.Take
  - price: Till.Take
''';

const _model = 'packages/shop/test_models/till';

void _tests(String root) {
  final source = File('$root/$_path');
  final stamps = File('$root/$_model/stamps.txt');
  void write(String path, String text) => File('$root/$path')
    ..createSync(recursive: true)
    ..writeAsStringSync(text);
  (int, String) run(String option) {
    final out = StringBuffer();
    final code = modelsCommand([option], root: root, out: out, err: out);
    return (code, '$out');
  }

  /// `--check` with [from] in the source replaced: its exit code, and the
  /// functions it names.
  String changed(String from, String to) {
    if (!_source.contains(from)) {
      throw StateError('Not in the source: $from');
    }
    source.writeAsStringSync(_source.replaceFirst(from, to));
    final (code, text) = run('--check');
    source.writeAsStringSync(_source);
    final names = RegExp(r'^  (\S+) \(', multiLine: true).allMatches(text);
    return [code, for (final name in names) name[1]].join(' ');
  }

  write(_path, _source);
  write('$_model/Till.tla', '''
---- MODULE Till ----
Init == open
Take(i) == count < 3
Drop == TRUE
''');
  // Runs the code itself, and is not in TLA+.
  write('packages/shop/test_models/real/main.dart', 'void main() {}');
  write('packages/plain/lib/plain.dart', '');

  check('a model without a list', run('--check'), (
    1,
    '$_model has no stamps.txt: which code do its steps stand for?\n',
  ));
  write('$_model/stamps.txt', _stamps);
  check('not stamped yet', run('--check').$1, 1);
  check('--stamp', run('--stamp'), (0, '$_model: 12 stamped.\n'));
  final stamped = stamps.readAsStringSync();
  check(
    '--stamp writes the hashes and nothing else',
    stamped.replaceAll(RegExp('^  [0-9a-f]{12} ', multiLine: true), '  - '),
    _stamps,
  );
  check('stamped', run('--check'), (
    0,
    'Models: 1. Their code is as it was when they were stamped.\n',
  ));

  // What changes nothing.
  check('a comment', changed('// too late', '// not any more'), '0');
  check('a comment more', changed('_count += ', '/* n */ _count += '), '0');
  check('a doc comment', changed('// Takes one.', '/// Takes it.'), '0');
  check('an annotation', changed('  @override\n', ''), '0');
  check(
    'the format, with the comma it adds',
    changed(
      '(int now, {int wanted = 1})',
      '(\n int now, {\nint wanted = 1,\n})',
    ),
    '0',
  );
  check('line ends', changed(_source, _source.replaceAll('\n', '\r\n')), '0');
  check(
    'a comment and the indentation in a script',
    changed("  redis.call('DEL'", "  -- it is ours\n      redis.call('DEL'"),
    '0',
  );
  check(
    'what is not listed',
    changed('int _count = 0;', 'int _count = 1;'),
    '0',
  );

  // What does.
  check('a guard', changed('now >= 10', 'now > 10'), '1 Till.take');
  check('a default', changed('wanted = 1', 'wanted = 2'), '1 Till.take');
  check('a script', changed('== ARGV[1]', '~= ARGV[1]'), '1 Till._script');
  check('a constant', changed('most = 3', 'most = 4'), '1 Till.most');
  check('a setter', changed('_count = value', '_count = 0'), '1 Till.count');
  check('a getter', changed('=> _count;', '=> 0;'), '1 Till.count');
  check(
    'a constructor',
    changed('open = false', 'open = true'),
    '1 Till.closed',
  );
  check('an enum', changed('worth => 1', 'worth => 2'), '1 Coin.worth');
  check('a mixin', changed("print('ring')", 'print(1)'), '1 Bell.ring');
  check('an extension', changed('this ~/ 2', 'this ~/ 3'), '1 Change.half');
  check('a function', changed('till.take(1)', 'till.take(2)'), '1 sell');
  check('a variable', changed('price = 5', 'price = 6'), '1 price');

  // A piece of a function.
  check('beside the piece', changed("'begin ", "'start "), '0');
  check('in the piece', changed("'taken'", "'mine'"), '1 Till.work/take');
  check('a piece that is gone', changed('if (take(1)) {', 'if (open) {'), '1');

  source.writeAsStringSync(_source.replaceFirst('now >= 10', 'now > 10'));
  check('what it says', run('--check').$2, '''
$_model: the code has changed that these steps stand for:
  Till.take ($_path:17): Till.Take
Look at each step: does it still do what the code does? If not, change the model.
Then run check.sh there (and mutants.sh, when the model changed), and
  dart run tool/models.dart --stamp=till
''');
  check('another model', run('--stamp=other').$1, 64);
  check('one model', run('--stamp=till'), (0, '$_model: 1 stamped.\n'));
  final lines = stamps.readAsLinesSync();
  check(
    'one line is written',
    [
      for (final (i, line) in stamped.trimRight().split('\n').indexed)
        if (line != lines[i]) line.substring(15),
    ],
    ['Till.take: Till.Take'],
  );
  check('and then', run('--check').$1, 0);

  // What a hand has to mend: --stamp does not.
  source.writeAsStringSync(_source.replaceAll('take(', 'grab('));
  for (final option in ['--check', '--stamp']) {
    final (code, text) = run(option);
    check('renamed, $option', code, 1);
    check(
      'renamed, $option: says so',
      text.startsWith(
        '$_model/stamps.txt:4: Till.take is not in $_path any more.',
      ),
      true,
    );
  }
  source.deleteSync();
  check('the file is gone', run('--check').$1, 1);
  source.writeAsStringSync(_source);
  for (final (name, line, message) in [
    (
      'no such step',
      '  - Till.most: Till.Give',
      'the model has no step Till.Give',
    ),
    (
      'no such module',
      '  - Till.most: Shop.Take',
      'the model has no step Shop.Take',
    ),
    ('no step', '  - Till.most:', 'neither a file nor'),
    ('a conflict', '<<<<<<< HEAD', 'neither a file nor'),
  ]) {
    stamps.writeAsStringSync('$_path\n$line\n');
    final (code, text) = run('--stamp');
    check(
      name,
      '$code ${text.startsWith('$_model/stamps.txt:2: $message')}',
      '1 true',
    );
  }

  for (final args in [
    <String>[],
    ['--write'],
    ['--check=till'],
    ['--check', '--stamp'],
  ]) {
    final err = StringBuffer();
    check('usage $args', modelsCommand(args, root: root, err: err), 64);
  }
}
