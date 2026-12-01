import 'package:daravel/daravel.dart';

import 'user.dart';

/// A note of the workspace, owned by one [User].
final class Note extends Model {
  static final ModelDefinition<Note> definition = ModelDefinition<Note>(
    table: 'notes',
    factory: Note.new,
    fillable: ['user_id', 'title', 'body', 'archived_at'],
    casts: {
      'archived_at': Cast.dateTime,
      'created_at': Cast.dateTime,
      'updated_at': Cast.dateTime,
    },
    relations: {
      'user': () =>
          BelongsTo<User>(() => User.definition, foreignKey: 'user_id'),
    },
  );

  @override
  ModelDefinition<Note> get modelDefinition => Note.definition;

  // <dartisan:statics>
  static ModelQuery<Note> query() => definition.query();
  static Future<Note?> find(Object id) => query().find(id);
  static Future<Note> create(Map<String, Object?> attributes) =>
      query().create(attributes);
  static ModelQuery<Note> where(
    Object column, [
    Object? operatorOrValue = QueryBuilder.absent,
    Object? value = QueryBuilder.absent,
  ]) => query().where(column, operatorOrValue, value);
  // </dartisan:statics>

  // <dartisan:accessors>
  int get id => getAttr('id');
  int get userId => getAttr('user_id');
  String get title => getAttr('title');
  set title(String value) => setAttr('title', value);
  String get body => getAttr('body');
  set body(String value) => setAttr('body', value);
  DateTime? get archivedAt => getAttr('archived_at');
  set archivedAt(DateTime? value) => setAttr('archived_at', value);
  DateTime? get createdAt => getAttr('created_at');
  // </dartisan:accessors>

  /// What a tool or resource shows of the note.
  Map<String, Object?> toSummary() => <String, Object?>{
    'id': id,
    'title': title,
    'archived': archivedAt != null,
    'uri': 'notes://$id',
  };
}
