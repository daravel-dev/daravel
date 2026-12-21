/// What `request:sync` reads from a form request file and writes back: the
/// typed input of a `FormRequest<Input>` (wave 9, W9.5), one getter per
/// `static const x = Field<T>('key')` of the request class.
library;

import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;

import 'generator.dart';
import 'region_format.dart';
import 'source_text.dart';

/// One `Field` of a request: its constant [name], its value [type] and its
/// input [key].
typedef RequestField = ({String name, String type, String key});

/// A `Field` of a request that `request:sync` writes no getter for: its
/// constant [name] and the [reason], said to the user (`--check` fails
/// while there is one).
typedef SkippedField = ({String name, String reason});

/// A form request file as `request:sync` reads it.
final class RequestSource {
  /// What `request:sync` reads from a request file.
  const RequestSource({
    required this.className,
    required this.inputType,
    required this.fields,
    this.skipped = const [],
  });

  /// The first `class X extends FormRequest<XInput>` of [source] and the
  /// `Field` constants it declares, read from the parsed declarations
  /// (however they are wrapped, commented or annotated); null when the
  /// file has no typed form request.
  static RequestSource? parse(String source) {
    final unit = parseString(content: source, throwIfDiagnostics: false).unit;
    for (final declaration in unit.declarations) {
      if (declaration is! ClassDeclaration) {
        continue;
      }
      final superclass = declaration.extendsClause?.superclass;
      final arguments = superclass?.typeArguments?.arguments;
      if (superclass?.name.lexeme != 'FormRequest' ||
          superclass?.importPrefix != null ||
          arguments?.length != 1) {
        continue;
      }
      final input = arguments!.single;
      if (input is! NamedType ||
          input.importPrefix != null ||
          input.typeArguments != null ||
          input.question != null) {
        continue;
      }
      final fields = <RequestField>[];
      final skipped = <SkippedField>[];
      for (final member in declaration.body.members) {
        if (member is! FieldDeclaration) {
          continue;
        }
        for (final variable in member.fields.variables) {
          switch (_field(member, variable)) {
            case (field: final field?, reason: _):
              fields.add(field);
            case (field: null, reason: final reason?):
              skipped.add((name: variable.name.lexeme, reason: reason));
            case _:
          }
        }
      }
      return RequestSource(
        className: declaration.namePart.typeName.lexeme,
        inputType: input.name.lexeme,
        fields: fields,
        skipped: skipped,
      );
    }
    return null;
  }

  /// [variable] of [member] as a field, or why it gets no getter; null
  /// when it is no `Field` at all.
  static ({RequestField? field, String? reason})? _field(
    FieldDeclaration member,
    VariableDeclaration variable,
  ) {
    final (:typeArguments, :arguments) = switch (variable.initializer) {
      MethodInvocation(
        target: null || SimpleIdentifier(),
        operator: null || Token(lexeme: '.'),
        methodName: SimpleIdentifier(name: 'Field'),
        :final typeArguments,
        :final argumentList,
      ) =>
        (typeArguments: typeArguments, arguments: argumentList),
      InstanceCreationExpression(
        constructorName: ConstructorName(
          type: NamedType(name: Token(lexeme: 'Field'), :final typeArguments),
          name: null,
        ),
        :final argumentList,
      ) =>
        (typeArguments: typeArguments, arguments: argumentList),
      _ => (typeArguments: null, arguments: null),
    };
    final declared = switch (member.fields.type) {
      NamedType(name: Token(lexeme: 'Field'), :final typeArguments) =>
        typeArguments,
      _ => null,
    };
    if (arguments == null) {
      return declared == null
          ? null
          : (field: null, reason: 'its value is not a `Field<T>(...)` call');
    }
    if (!member.isStatic || !(member.fields.isConst || member.fields.isFinal)) {
      return (field: null, reason: 'it is not a `static const` of the class');
    }
    final type = (typeArguments ?? declared)?.arguments;
    if (type == null || type.length != 1) {
      return (
        field: null,
        reason: 'it has no type: write `Field<T>(...)` with its value type',
      );
    }
    final key = arguments.arguments.length == 1
        ? _key(arguments.arguments.single)
        : null;
    if (key == null) {
      return (
        field: null,
        reason:
            'its key is not one string literal: write '
            "`Field<T>('key')`",
      );
    }
    return (
      field: (
        name: variable.name.lexeme,
        type: type.single.toSource(),
        key: key,
      ),
      reason: null,
    );
  }

  /// [argument]'s value as the body of a single-quoted Dart literal: as
  /// written for a single-quoted one (it is Dart source already, escapes
  /// included), escaped for a double-quoted, raw or multi-line one; null
  /// for anything else (a name, an interpolation, adjacent strings, a
  /// literal left open).
  static String? _key(Argument argument) {
    if (argument is NamedArgument ||
        argument.argumentExpression is! SimpleStringLiteral) {
      return null;
    }
    final literal = argument.argumentExpression as SimpleStringLiteral;
    // Synthetic: the parser closed a literal left open.
    if (literal.isSynthetic) {
      return null;
    }
    if (literal.isSingleQuoted && !literal.isRaw && !literal.isMultiline) {
      final text = literal.literal.lexeme;
      return text.substring(1, text.length - 1);
    }
    return dartStringBody(literal.value);
  }

  /// The request class.
  final String className;

  /// The input type named in `FormRequest<...>`.
  final String inputType;

  /// The `Field` constants, in source order.
  final List<RequestField> fields;

  /// The `Field` declarations of the class that get no getter, in source
  /// order: `request:sync` names them and `--check` fails on them.
  final List<SkippedField> skipped;
}

const String _inputStart = '// <dartisan:input>';
const String _inputEnd = '// </dartisan:input>';

/// The `<dartisan:input>` region of [request]: its input type with one
/// getter per field, and `typed`, every field by its input key (left out
/// when a field is itself named `typed`). Laid out by [formatter] (the
/// default `dart format` settings when null), so a synced file stays
/// format-clean; written as generated when it cannot be formatted.
String inputRegion(RequestSource request, {RegionFormatter? formatter}) {
  // The key is the literal's source text from the same file: copied, not
  // escaped again (that would change its value).
  String key(String k) => "'$k'";
  final code = [
    _inputStart,
    '/// The validated input of [${request.className}], one getter per `Field`',
    '/// (written by `dartisan request:sync`; edit the fields, not this).',
    'extension type const ${request.inputType}(ValidatedData _data) '
        'implements ValidatedData {',
    for (final f in request.fields)
      '  ${f.type} get ${f.name} => '
          '_data.field(${request.className}.${f.name});',
    if (!_hidesTyped(request)) ...[
      '',
      '  /// Every field by its input key, as its declared type: the values '
          'are',
      "  /// converted (`'4'` is `4` for a `Field<int>`), unlike the raw map "
          'of',
      '  /// [ValidatedData]. `expectFormRequestTyped` reads every field with '
          'it.',
      '  Map<String, Object?> get typed => {'
          '${[for (final f in request.fields) '${key(f.key)}: ${f.name}'].join(', ')}'
          '};',
    ],
    '}',
    _inputEnd,
  ].join('\n');
  return (formatter ?? RegionFormatter()).topLevel(code);
}

bool _hidesTyped(RequestSource request) =>
    request.fields.any((f) => f.name == 'typed');

/// What `request:sync` makes of one request file: the new [source] (null
/// when the file has no typed request or declares its input type by hand)
/// and a [note] saying why.
typedef RequestSync = ({String? source, String? note});

/// [source] with its `<dartisan:input>` region written for its fields:
/// replaced when present, appended at the end otherwise (an extension
/// type is a top-level declaration).
RequestSync syncRequestSource(String source, {RegionFormatter? formatter}) {
  final request = RequestSource.parse(source);
  if (request == null) {
    return (source: null, note: 'no `extends FormRequest<Input>`; skipped');
  }
  final region = inputRegion(request, formatter: formatter);
  final note = _hidesTyped(request)
      ? 'a field is named `typed`, so ${request.inputType} has no `typed` '
            'map; pass your own read: to expectFormRequestTyped'
      : null;
  final start = source.indexOf(_inputStart);
  final end = source.indexOf(_inputEnd);
  if (start != -1 && end > start) {
    return (
      source:
          '${source.substring(0, start)}$region'
          '${source.substring(end + _inputEnd.length)}',
      note: note,
    );
  }
  if (RegExp('extension\\s+type\\s+(const\\s+)?${request.inputType}\\b')
      .hasMatch(source)) {
    return (
      source: null,
      note:
          '${request.inputType} is declared by hand (no '
          '$_inputStart region); left as it is',
    );
  }
  final base = source.endsWith('\n') ? source : '$source\n';
  return (source: '$base\n$region\n', note: note);
}

/// `request:sync [Request] [--check]`: writes the typed input of each form
/// request in `lib/app/http/requests` from its `Field` constants. With
/// `--check` nothing is written, and the exit code is 1 when a region is
/// out of date (for CI). Either way the exit code is 1 when a `Field` of
/// a request gets no getter (each is named, with the reason).
final class RequestSyncCommand extends Command<int> {
  /// The `dartisan request:sync` command.
  RequestSyncCommand() {
    argParser.addFlag(
      'check',
      negatable: false,
      help:
          'Write nothing; exit 1 when an input type is out of date or a '
          'Field has no getter.',
    );
  }

  @override
  String get name => 'request:sync';

  @override
  String get description => '''
Write the typed input of form requests from their Field constants.

Only sources are read and written: the global dartisan runs it in the
project's dartisan_cli without compiling the application, so it works
while a request names an input type that does not exist yet. Without the
global dartisan, `dart run dartisan_cli:dartisan request:sync` from the
project does the same; `dart run bin/dartisan.dart request:sync` compiles
the application first. (model:sync does not compile it either: it reads
the schema through a connection from the environment.)''';

  @override
  Future<int> run() async {
    final paths = ProjectPaths.locate();
    final dir = Directory(paths.requests);
    if (!dir.existsSync()) {
      stdout.writeln('No form requests found in lib/app/http/requests.');
      return 0;
    }
    final only = argResults!.rest.isEmpty
        ? null
        : Naming.snake(argResults!.rest.first);
    final check = argResults!['check'] as bool;
    // The project's language version and page width, as dart format.
    final formatter = RegionFormatter.forProject(paths.root);
    var stale = 0;
    var incomplete = 0;
    for (final file in dir.listSync().whereType<File>().where(
      (f) => f.path.endsWith('.dart'),
    )) {
      if (only != null && p.basenameWithoutExtension(file.path) != only) {
        continue;
      }
      final name = p.basename(file.path);
      final source = file.readAsStringSync();
      final sync = syncRequestSource(source, formatter: formatter);
      final updated = sync.source;
      if (updated == null) {
        if (sync.note != null && RequestSource.parse(source) != null) {
          stdout.writeln('$name: ${sync.note}.');
        }
        continue;
      }
      if (updated == source) {
        stdout.writeln('$name: up to date.');
      } else if (check) {
        stale++;
        stdout.writeln('$name: out of date; run dartisan request:sync.');
      } else {
        file.writeAsStringSync(updated);
        stdout.writeln('$name: input type written.');
      }
      if (sync.note != null) {
        stdout.writeln('$name: ${sync.note}.');
      }
      // A Field with no getter: the input type does not cover the request,
      // whatever the region says.
      final skipped = RequestSource.parse(source)?.skipped ?? const [];
      for (final field in skipped) {
        stdout.writeln(
          '$name: `${field.name}` has no getter: ${field.reason}.',
        );
      }
      if (skipped.isNotEmpty) {
        incomplete++;
      }
    }
    return stale + incomplete == 0 ? 0 : 1;
  }
}
