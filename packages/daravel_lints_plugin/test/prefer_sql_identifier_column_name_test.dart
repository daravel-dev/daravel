// test_reflective_loader runs the methods named test_..., so they cannot be
// lowerCamelCase.
// ignore_for_file: non_constant_identifier_names

import 'package:analyzer_testing/analysis_rule/analysis_rule.dart';
import 'package:daravel_lints_plugin/daravel_lints_plugin.dart';
import 'package:test_reflective_loader/test_reflective_loader.dart';

/// `prefer_sql_identifier` in the editor accepts the name of a typed
/// column (`Post.cols.userId.name`, #707) and, knowing the resolved types,
/// only when the column is a `ModelColumn`.
void main() {
  defineReflectiveSuite(() {
    defineReflectiveTests(PreferSqlIdentifierColumnNameTest);
  });
}

@reflectiveTest
class PreferSqlIdentifierColumnNameTest extends AnalysisRuleTest {
  @override
  void setUp() {
    rule = DaravelAnalysisRule.preferSqlIdentifier(ModelIndexCache());
    super.setUp();
    newFile('$testPackageRootPath/lib/src/model.dart', '''
class Query {
  Query whereIn(String column, List<Object?> values) => this;
  Query whereNull(String column) => this;
}
abstract class Model {}
extension type const ModelColumn<M extends Model, V>._(String name)
    implements Object {
  const ModelColumn(String name) : this._(name);
}
''');
  }

  String get _postFile => '$testPackageRootPath/lib/app/models/post.dart';

  static const _post = '''
import '../../src/model.dart';
final class Post extends Model {
  static const cols = (
    userId: ModelColumn<Post, int>('user_id'),
    deletedAt: ModelColumn<Post, DateTime?>('deleted_at'),
  );
  static Query query() => Query();
  static Query byAuthors(List<int> ids) =>
      query().whereIn(cols.userId.name, ids).whereNull(cols.deletedAt.name);
}
''';

  Future<void> test_the_name_of_a_model_column_is_accepted() async {
    newFile(_postFile, _post);
    const source = '''
import 'models/post.dart';

void f(List<int> ids) {
  Post.query().whereIn(Post.cols.userId.name, ids);
  Post.query().whereNull(Post.cols.deletedAt.name);
}
''';
    final file = '$testPackageRootPath/lib/app/posts.dart';
    newFile(file, source);
    await assertNoDiagnosticsInFile(_postFile);
    await assertNoDiagnosticsInFile(file);
  }

  Future<void> test_a_name_in_cols_that_is_not_a_model_column() async {
    newFile(_postFile, _post);
    const source = '''
import 'models/post.dart';

final class Label {
  const Label(this.name);
  final String name;
}

final class Box {
  static const cols = (title: Label('title'));
}

void f(List<int> ids) {
  Post.query().whereIn(Box.cols.title.name, ids);
}
''';
    final file = '$testPackageRootPath/lib/app/boxes.dart';
    newFile(file, source);
    const column = 'Box.cols.title.name';
    await assertDiagnosticsInFile(file, [
      lint(normalizeSource(source).indexOf(column), column.length),
    ]);
  }
}
