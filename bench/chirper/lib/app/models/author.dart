import 'package:daravel/daravel.dart';

final class Author extends Model {
  static final ModelDefinition<Author> definition = ModelDefinition<Author>(
    table: 'authors',
    factory: Author.new,
    fillable: [],
    hidden: [],
    casts: {'created_at': Cast.dateTime, 'updated_at': Cast.dateTime},
  );

  @override
  ModelDefinition<Author> get modelDefinition => Author.definition;

  // <dartisan:statics>
  static ModelQuery<Author> query() => definition.query();
  static Future<Author?> find(Object id) => query().find(id);
  static Future<Author> findOrFail(Object id) => query().findOrFail(id);
  static Future<Author> create(Map<String, Object?> attributes) =>
      query().create(attributes);
  static Future<ModelCollection<Author>> all() => query().get();
  static ModelQuery<Author> where(
    Object column, [
    Object? operatorOrValue = QueryBuilder.absent,
    Object? value = QueryBuilder.absent,
  ]) => query().where(column, operatorOrValue, value);
  // </dartisan:statics>

  // <dartisan:accessors>
  /// The columns of `authors`, for typed queries: `Author.cols.id`.
  static const cols = (
    id: ModelColumn<Author, int>('id'),
    username: ModelColumn<Author, String>('username'),
    createdAt: ModelColumn<Author, DateTime?>('created_at'),
    updatedAt: ModelColumn<Author, DateTime?>('updated_at'),
  );
  int get id => getAttr('id');
  String get username => getAttr('username');
  set username(String value) => setAttr('username', value);
  DateTime? get createdAt => getAttr('created_at');
  DateTime? get updatedAt => getAttr('updated_at');
  // </dartisan:accessors>
}
