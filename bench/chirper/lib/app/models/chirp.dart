import 'package:daravel/daravel.dart';

import 'author.dart';

final class Chirp extends Model {
  static final ModelDefinition<Chirp> definition = ModelDefinition<Chirp>(
    table: 'chirps',
    factory: Chirp.new,
    fillable: [],
    hidden: [],
    casts: {'created_at': Cast.dateTime, 'updated_at': Cast.dateTime},
    relations: {'author': () => BelongsTo<Author>(() => Author.definition)},
  );

  @override
  ModelDefinition<Chirp> get modelDefinition => Chirp.definition;

  // <dartisan:statics>
  static ModelQuery<Chirp> query() => definition.query();
  static Future<Chirp?> find(Object id) => query().find(id);
  static Future<Chirp> findOrFail(Object id) => query().findOrFail(id);
  static Future<Chirp> create(Map<String, Object?> attributes) =>
      query().create(attributes);
  static Future<ModelCollection<Chirp>> all() => query().get();
  static ModelQuery<Chirp> where(
    Object column, [
    Object? operatorOrValue = QueryBuilder.absent,
    Object? value = QueryBuilder.absent,
  ]) => query().where(column, operatorOrValue, value);
  // </dartisan:statics>

  // <dartisan:accessors>
  /// The columns of `chirps`, for typed queries: `Chirp.cols.id`.
  static const cols = (
    id: ModelColumn<Chirp, int>('id'),
    text: ModelColumn<Chirp, String>('text'),
    authorId: ModelColumn<Chirp, int>('author_id'),
    createdAt: ModelColumn<Chirp, DateTime?>('created_at'),
    updatedAt: ModelColumn<Chirp, DateTime?>('updated_at'),
  );
  int get id => getAttr('id');
  String get text => getAttr('text');
  set text(String value) => setAttr('text', value);
  int get authorId => getAttr('author_id');
  set authorId(int value) => setAttr('author_id', value);
  DateTime? get createdAt => getAttr('created_at');
  DateTime? get updatedAt => getAttr('updated_at');

  /// The relations of `Chirp`, for typed eager loading: `Chirp.rels.author`.
  static const rels = (author: RelationToken<Chirp, Author>('author'));
  Author? get author => related('author');
  Future<Author?> loadAuthor() async {
    await load([rels.author]);
    return author;
  }
  // </dartisan:accessors>
}

// <dartisan:relation-path>
/// The relations of [Chirp] after any relation path that ends at
/// one: the path, then `author` (written by `dartisan model:sync`
/// from `Chirp.rels`).
extension ChirpRelationPath<Root extends Model> on RelationToken<Root, Chirp> {
  /// The path, then `author`: `<path>.author`.
  RelationToken<Root, Author> get author => nested(Chirp.rels.author);
}
// </dartisan:relation-path>
