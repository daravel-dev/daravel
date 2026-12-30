import 'dart:io';

import 'package:analyzer/dart/analysis/analysis_context_collection.dart';
import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/src/model_sync.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Columns named like a member that the model has already, and the columns
/// that the framework writes, whatever the model calls them.
void main() {
  String word({String options = '', String statics = '', String more = ''}) =>
      '''
import 'package:daravel/daravel.dart';

final class Word extends Model {
  static final ModelDefinition<Word> definition = ModelDefinition<Word>(
    table: 'words',
    factory: Word.new,
    guarded: const [],
    $options
  );

  @override
  ModelDefinition<Word> get modelDefinition => Word.definition;
$statics$more
  // <dartisan:accessors>
  // </dartisan:accessors>
}
''';
  const region = '''
  // <dartisan:statics>
  // </dartisan:statics>
''';
  const id = ColumnInfo(
    name: 'id',
    type: 'INTEGER',
    nullable: false,
    primary: true,
    autoIncrement: true,
  );
  ColumnInfo text(String name, {bool nullable = false}) =>
      ColumnInfo(name: name, type: 'TEXT', nullable: nullable);

  /// What the analyzer says of each of [sources]; one session for them all,
  /// for that is what takes the time.
  Future<Map<String, List<String>>> errorsOf(
    Map<String, String> sources,
  ) async {
    final dir = Directory(
      p.normalize(p.absolute('.dart_tool/model_sync_names')),
    )..createSync(recursive: true);
    for (final MapEntry(:key, :value) in sources.entries) {
      File(p.join(dir.path, '$key.dart')).writeAsStringSync(value);
    }
    final session = AnalysisContextCollection(includedPaths: [dir.path])
        .contextFor(dir.path)
        .currentSession;
    return {
      for (final name in sources.keys)
        name: [
          for (final d in ((await session.getErrors(
            p.join(dir.path, '$name.dart'),
          )) as ErrorsResult).diagnostics)
            d.message,
        ],
    };
  }

  test('a column named like a method of Model gets no accessor', () {
    final model = p.join(
      '..',
      'daravel',
      'lib',
      'src',
      'database',
      'orm',
      'model.dart', //
    );
    final unit = parseString(content: File(model).readAsStringSync()).unit;
    final methods = {
      for (final declaration in unit.declarations.whereType<ClassDeclaration>())
        if (const {
          'Model',
          '_ModelHooks',
        }.contains(declaration.namePart.typeName.lexeme))
          for (final member
              in (declaration.body as BlockClassBody).members
                  .whereType<MethodDeclaration>())
            if (!member.isGetter &&
                !member.isSetter &&
                !member.isStatic &&
                !member.isOperator &&
                !member.name.lexeme.startsWith('_'))
              member.name.lexeme,
    };
    expect(methods, containsAll(['fill', 'load', 'update', 'getAttr']));
    expect(
      methods.difference({...reservedAccessors, 'toString', 'noSuchMethod'}),
      isEmpty,
      reason: 'a getter over a method does not compile',
    );
  });

  test('models with such columns compile, and cols has them', () async {
    final source = word(statics: region);
    const names = [
      'load', 'related', 'update', 'definition', 'query', 'all', //
      'create_with', 'title',
    ];
    final synced = syncModelSource(source, ModelSource.parse(source)!, [
      id,
      for (final name in names) text(name),
    ]);
    expect(synced.source, contains('String get title'));
    for (final name in names) {
      expect(synced.source, contains("ModelColumn<Word, String>('$name')"));
    }
    expect(synced.warnings, contains(startsWith('Skipped column [query]')));
    // Once more, from what was written.
    final again = syncModelSource(
      synced.source!,
      ModelSource.parse(synced.source!)!,
      [id, for (final name in names) text(name)],
    );
    expect(again.source, synced.source);

    // Without the static method the accessor is free.
    final own = word(
      more: '\n  static ModelQuery<Word> where(String a) => throw a;\n',
    );
    final bare = syncModelSource(own, ModelSource.parse(own)!, [
      id,
      text('query'),
      text('where'),
    ]).source!;
    expect(bare, contains('String get query'));
    expect(bare, isNot(contains('String get where')));

    expect(await errorsOf({'word': synced.source!, 'bare': bare}), {
      'word': isEmpty,
      'bare': isEmpty,
    });
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('every static of the class keeps its name, and of no other class', () {
    final source =
        '''
${word(more: '''

  static Future<T> fetch<T>(T key) async => key;
  static ({int a, int b}) pair() => (a: 1, b: 2);
  static int Function(int) maker() => (x) => x;
  static int get status => 0;
  static const color = 'red', shade = 'dark';
  static final Map<String, int> _cache = {}, sizes = {};
  void size() {
    // static String title() => '';
  }
''')}
final class Helper {
  static String title() => '';
  static ModelQuery<Word> query() => throw '';
}
''';
    final model = ModelSource.parse(source)!;
    final names = {
      for (final (:column, :getter, field: _) in columnNames([
        for (final name in [
          'fetch', 'pair', 'maker', 'status', 'color', 'shade', 'sizes', //
          'title', 'query',
        ])
          text(name),
      ], reserved: model.staticMethods))
        if (getter != null) column.name,
    };
    expect(names, {'title', 'query'});
  });

  group('the framework writes', () {
    /// The parameters of `createWith` and the setters.
    ({List<String> parameters, List<String> setters}) written(
      String options,
      List<String> columns,
    ) {
      final plan = planAccessors(ModelSource.parse(word(options: options))!, [
        id,
        text('title'),
        for (final name in columns) text(name),
      ]);
      final create = plan.lines.indexWhere((l) => l.contains(' createWith({'));
      return (
        parameters: [
          for (final line
              in plan.lines
                  .skip(create + 1)
                  .takeWhile((l) => !l.contains('})')))
            line.trim().split(' ').last.replaceAll(',', ''),
        ],
        setters: [
          for (final line in plan.lines)
            ?RegExp(r'^  set (\w+)\(').firstMatch(line)?.group(1),
        ],
      );
    }

    void same(String options, List<String> columns, List<String> expected) {
      final (:parameters, :setters) = written(options, columns);
      expect(parameters, ['title', ...expected]);
      expect(setters, ['title', ...expected]);
    }

    test('the dates under the names of the model', () {
      same(
        "createdAt: 'made_on', updatedAt: 'changed_on', softDeletes: true, "
        "deletedAt: 'gone_on',",
        ['made_on', 'changed_on', 'gone_on'],
        [],
      );
      // These are the application's then.
      same("createdAt: 'made_on',", ['made_on', 'created_at'], ['createdAt']);
    });

    test('no dates where the model has none', () {
      same(
        'timestamps: false,',
        ['created_at', 'updated_at'],
        ['createdAt', 'updatedAt'],
      );
      same('', ['created_at', 'updated_at'], []);
      // Not told from the source: as if it had them.
      same('timestamps: stamped,', ['created_at', 'updated_at'], []);
      same('softDeletes: soft,', ['deleted_at'], []);
    });
  });
}
