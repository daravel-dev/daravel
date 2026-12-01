import 'package:daravel/daravel.dart';
import 'package:mcp_demo/app/models/note.dart';
import 'package:mcp_demo/app/models/user.dart';

/// Two members with a few notes each (`dartisan migrate --seed`); every
/// member signs in with "password". `dartisan demo:token ana@example.com`
/// gives a token for the workspace server.
final class DatabaseSeeder extends Seeder {
  const DatabaseSeeder();

  @override
  Future<void> run() async {
    final password = await Hash.make('password');
    for (final (name, email) in const [
      ('Ana', 'ana@example.com'),
      ('Budi', 'budi@example.com'),
    ]) {
      final user = await User.create({
        'name': name,
        'email': email,
        'password': password,
      });
      for (final title in const ['Release checklist', 'Customer call']) {
        await Note.create({
          'user_id': user.id,
          'title': '$title ($name)',
          'body': 'Notes of $name about ${title.toLowerCase()}.',
        });
      }
    }
  }
}
