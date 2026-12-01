import 'package:daravel/daravel.dart';

import 'note.dart';

/// A member of the workspace; authenticates with personal access tokens.
final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name', 'email', 'password'],
    hidden: ['password', 'remember_token'],
    casts: {
      'email_verified_at': Cast.dateTime,
      'created_at': Cast.dateTime,
      'updated_at': Cast.dateTime,
    },
    relations: {
      'notes': () =>
          HasMany<Note>(() => Note.definition, foreignKey: 'user_id'),
    },
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;

  // <dartisan:statics>
  static ModelQuery<User> query() => definition.query();
  static Future<User?> find(Object id) => query().find(id);
  static Future<User> findOrFail(Object id) => query().findOrFail(id);
  static Future<User> create(Map<String, Object?> attributes) =>
      query().create(attributes);
  static ModelQuery<User> where(
    Object column, [
    Object? operatorOrValue = QueryBuilder.absent,
    Object? value = QueryBuilder.absent,
  ]) => query().where(column, operatorOrValue, value);
  // </dartisan:statics>

  // <dartisan:accessors>
  int get id => getAttr('id');
  String get name => getAttr('name');
  set name(String value) => setAttr('name', value);
  String get email => getAttr('email');
  set email(String value) => setAttr('email', value);
  DateTime? get createdAt => getAttr('created_at');
  // </dartisan:accessors>
}
