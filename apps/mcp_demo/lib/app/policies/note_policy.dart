import 'package:daravel/daravel.dart';

import '../models/note.dart';
import '../models/user.dart';

/// Members see and change their own notes only.
final class NotePolicy extends Policy<Note> {
  const NotePolicy();

  @override
  Object? view(Authenticatable? user, Note model) => _owns(user, model);

  @override
  Object? update(Authenticatable? user, Note model) => _owns(user, model);

  @override
  Object? delete(Authenticatable? user, Note model) => _owns(user, model);

  static Object _owns(Authenticatable? user, Note note) =>
      user is User && user.id == note.userId
      ? true
      : const AuthResponse.deny('This note belongs to another member.');
}
