import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:analyzer/source/line_info.dart';
import 'package:crypto/crypto.dart';

/// Tells when code has changed that a TLA+ model was drawn from:
/// `dart run tool/models.dart --check` (CI).
///
/// The models in `packages/*/test_models/` are made by hand, and TLC looks at
/// the drawing alone: it stays green when the code goes another way. So each
/// has a `stamps.txt` with the functions, SQL and scripts that its steps
/// stand for, by file, and a hash of each one's source:
///
/// ```text
/// packages/daravel/lib/src/cache/stores.dart
///   3f2a9c1b7d4e ProcessStore.acquireLock: Locks.answer Locks.giveUp
/// ```
///
/// The hash is of the tokens, so neither a comment nor `dart format` changes
/// it. A function that a listed one calls is a line of its own: a change of it
/// is not one of its caller. Of a long function that does much the model
/// leaves out, a piece: `JobProcessor._process/_finish` is the statements of
/// its body that name `_finish`, each whole. A guard that returns before them
/// is not in it, so a function that is the model's is listed whole.
///
/// After a look at the steps that are named, and `check.sh` of the model,
/// `--stamp=<model>` (its directory's name) writes the hashes anew. A line is
/// written by hand, with `-` for its hash.
void main(List<String> args) => exitCode = modelsCommand(args);

const String _usage =
    'Usage: dart run tool/models.dart --check | --stamp=<model>';

/// Runs the command in [root]; the exit code.
int modelsCommand(
  List<String> args, {
  String root = '.',
  StringSink? out,
  StringSink? err,
}) {
  final output = out ?? stdout;
  final errors = err ?? stderr;
  final [option, ...values] = args.length == 1
      ? args.single.split('=')
      : const [''];
  if (!(option == '--check' && values.isEmpty ||
      option == '--stamp' && values.length == 1)) {
    errors.writeln(_usage);
    return 64;
  }
  final only = values.firstOrNull;
  final models = [
    for (final model in _models(root))
      if (only == null || model.split('/').last == only) model,
  ];
  if (models.isEmpty) {
    errors.writeln('No model ${only ?? 'in packages/*/test_models'}.');
    return 64;
  }
  final code = _Code(root);
  var failed = false;
  for (final model in models) {
    if (!File('$root/$model/check.sh').existsSync()) {
      errors.writeln('$model has no check.sh, by which models.yml finds it.');
      failed = true;
    }
    final file = File('$root/$model/stamps.txt');
    if (!file.existsSync()) {
      errors.writeln(
        '$model has no stamps.txt: which code do its steps stand for?',
      );
      failed = true;
      continue;
    }
    final text = file.readAsStringSync();
    final (:wrong, :changed, :stamped) = _look(root, model, text, code);
    for (final problem in wrong) {
      errors.writeln('$model/$problem');
    }
    failed = failed || wrong.isNotEmpty;
    if (option == '--stamp') {
      if (stamped != text) {
        file.writeAsStringSync(stamped);
      }
      output.write(
        '$model: ${changed.length} stamped.\n'
        '${changed.map((line) => '  $line\n').join()}',
      );
      continue;
    }
    if (changed.isEmpty) {
      continue;
    }
    failed = true;
    errors.writeln(
      '$model: the code has changed that these steps stand for:\n'
      '${changed.map((line) => '  $line\n').join()}'
      'Look at each step: does it still do what the code does? If not, change '
      'the model.\n'
      'Then run $model/check.sh (and mutants.sh, when\n'
      'the model changed), and\n'
      '  dart run tool/models.dart --stamp=${model.split('/').last}',
    );
  }
  if (!failed && option == '--check') {
    output.writeln(
      'Models: ${models.length}. Their code is as it was when they were stamped.',
    );
  }
  return failed ? 1 : 0;
}

/// The directories with a model in TLA+, or the stamps of one, from [root].
List<String> _models(String root) => [
  for (final package in Directory('$root/packages').listSync())
    if (Directory('${package.path}/test_models') case final models
        when models.existsSync())
      for (final model in models.listSync().whereType<Directory>())
        if (model
            .listSync()
            .map(_name)
            .any((file) => file == 'stamps.txt' || file.endsWith('.tla')))
          'packages/${_name(package)}/test_models/${_name(model)}',
]..sort();

String _name(FileSystemEntity entity) =>
    entity.path.replaceAll(r'\', '/').split('/').last;

final RegExp _entry = RegExp(
  r'^  (-|[0-9a-f]{12}) ([\w.]+)(?:/(\w+))?:((?: \w+\.\w+)+)$',
);
final RegExp _file = RegExp(r'^packages/[\w/]+\.dart$');
final RegExp _comment = RegExp(r'\(\*.*?\*\)', dotAll: true);

/// What [text], the stamps of [model], says that is not so (`wrong`, for a
/// hand to mend), the lines whose code has `changed`, and the text with the
/// hashes as they are now (`stamped`).
({List<String> wrong, List<String> changed, String stamped}) _look(
  String root,
  String model,
  String text,
  _Code code,
) {
  final wrong = <String>[];
  final changed = <String>[];
  final lines = text.replaceAll('\r\n', '\n').split('\n');
  final modules = <String, String?>{};
  String? path;
  for (final (i, line) in lines.indexed) {
    if (line.isEmpty || line.startsWith('#')) {
      continue;
    }
    void problem(String message) => wrong.add('stamps.txt:${i + 1}: $message');
    if (_file.hasMatch(line)) {
      path = line;
      continue;
    }
    final entry = _entry.firstMatch(line);
    if (entry == null || path == null) {
      problem('neither a file nor `  <hash> <function>: <Module.step>...`');
      continue;
    }
    final (hash, word, steps) = (entry[1]!, entry[3], entry[4]!.trim());
    final name = word == null ? entry[2]! : '${entry[2]}/$word';
    for (final step in steps.split(' ')) {
      final [module, action] = step.split('.');
      final source = modules.putIfAbsent(module, () {
        final file = File('$root/$model/$module.tla');
        return file.existsSync()
            ? file.readAsStringSync().replaceAll(_comment, '')
            : null;
      });
      if (source == null ||
          !RegExp('^$action(\\(.*\\))? ==', multiLine: true).hasMatch(source)) {
        problem('the model has no step $step');
      }
    }
    final now = code.of(path)[entry[2]]?.look(word);
    if (now == null) {
      problem(
        '$name is not in $path any more. What does the code do now where '
        '$steps stood for it? Name that here, with - for its hash, then --stamp',
      );
    } else if (now.hash != hash) {
      changed.add('$name ($path:${now.line}): $steps');
      lines[i] = line.replaceFirst(hash, now.hash);
    }
  }
  for (final file in Directory('$root/$model').listSync().map(_name)) {
    if (file.endsWith('.tla') && !modules.containsKey(file.split('.').first)) {
      wrong.add('stamps.txt: which code do the steps of $file stand for?');
    }
  }
  return (wrong: wrong, changed: changed, stamped: lines.join('\n'));
}

/// The declarations of the files that the models name, each file read once.
final class _Code {
  _Code(this._root);

  final String _root;
  final Map<String, Map<String, Declared>> _files = {};

  Map<String, Declared> of(String path) => _files.putIfAbsent(path, () {
    final file = File('$_root/$path');
    return file.existsSync() ? declarationsOf(file.readAsStringSync()) : {};
  });
}

/// What a file declares under one name: one declaration, or a getter and its
/// setter.
final class Declared {
  Declared._(this._lines);

  final LineInfo _lines;
  final List<AnnotatedNode> _nodes = [];

  /// The hash of its tokens and its line; of [word], those of the statements
  /// of its body that name it, or null when none does.
  ({String hash, int line})? look([String? word]) {
    final text = StringBuffer();
    int? line;
    for (final node in _nodes) {
      final pieces = word == null
          ? [(node.firstTokenAfterCommentAndMetadata, node.endToken)]
          : [
              for (final statement in _statements(node))
                if (_names(statement, word))
                  (statement.beginToken, statement.endToken),
            ];
      for (final (first, last) in pieces) {
        line ??= _lines.getLocation(first.offset).lineNumber;
        _write(first, last, text);
      }
    }
    return line == null
        ? null
        : (
            hash: sha256
                .convert(utf8.encode('$text'))
                .toString()
                .substring(0, 12),
            line: line,
          );
  }

  static List<Statement> _statements(AnnotatedNode node) {
    final body = switch (node) {
      FunctionDeclaration(:final functionExpression) => functionExpression.body,
      MethodDeclaration(:final body) => body,
      ConstructorDeclaration(:final body) => body,
      _ => null,
    };
    return body is BlockFunctionBody ? body.block.statements : const [];
  }

  static bool _names(Statement statement, String word) {
    Token? token = statement.beginToken;
    while (token != null && token.lexeme != word) {
      token = identical(token, statement.endToken) ? null : token.next;
    }
    return token != null;
  }
}

/// The top-level functions and variables of [source] (`name`), and the
/// members of its types (`Type.member`, `Type.new` for the unnamed
/// constructor).
Map<String, Declared> declarationsOf(String source) {
  final parsed = parseString(content: source, throwIfDiagnostics: false);
  final found = <String, Declared>{};
  void add(String prefix, AnnotatedNode node) {
    final names = switch (node) {
      FunctionDeclaration(:final name) ||
      MethodDeclaration(:final name) => [name.lexeme],
      ConstructorDeclaration(:final name) => [name?.lexeme ?? 'new'],
      FieldDeclaration(fields: final all) ||
      TopLevelVariableDeclaration(
        variables: final all,
      ) => [for (final variable in all.variables) variable.name.lexeme],
      _ => const <String>[],
    };
    for (final name in names) {
      (found['$prefix$name'] ??= Declared._(parsed.lineInfo))._nodes.add(node);
    }
  }

  for (final node in parsed.unit.declarations) {
    add('', node);
    final (type, members) = switch (node) {
      ClassDeclaration(:final namePart, :final body) => (
        namePart.typeName.lexeme,
        body.members,
      ),
      EnumDeclaration(:final namePart, :final body) => (
        namePart.typeName.lexeme,
        body.members,
      ),
      MixinDeclaration(:final name, :final body) => (name.lexeme, body.members),
      ExtensionDeclaration(:final name?, :final body) => (
        name.lexeme,
        body.members,
      ),
      _ => ('', const <ClassMember>[]),
    };
    for (final member in members) {
      add('$type.', member);
    }
  }
  return found;
}

/// In a string of several lines (SQL, a Lua script): the indentation of a
/// line, and all of it when it is a comment.
final RegExp _layout = RegExp(r'\r?\n[ \t]*(--[^\n]*(?=\n))?');

/// Writes the tokens [from] to [to], without those that `dart format` adds
/// and takes away: a comma before a closing bracket.
void _write(Token from, Token to, StringBuffer into) {
  for (Token? token = from; token != null; token = token.next) {
    final next = token.next?.lexeme;
    if (token.lexeme != ',' || next != ')' && next != ']' && next != '}') {
      into.writeln(
        token.lexeme.replaceAll(_layout, '\n').replaceAll(RegExp('\n+'), '\n'),
      );
    }
    if (identical(token, to)) {
      return;
    }
  }
}
