import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

/// `config/session.php` of laravel/laravel:
/// `Str::slug(env('APP_NAME', 'laravel'), '_').'_session'`. Under another name
/// the two applications would not share a visitor's session.
void main() {
  for (final (app, cookie) in const [
    ('My App', 'my_app_session'),
    ("Joe's Shop", 'joes_shop_session'),
    ('Café Déli', 'cafe_deli_session'),
    ('shop.test', 'shoptest_session'),
    ('my-app', 'my_app_session'),
    ('me@home', 'me_at_home_session'),
  ]) {
    test('of "$app" is $cookie', () {
      final config = SessionConfig.fromEnv(Env.fromMap({'APP_NAME': app}));
      expect(config.cookie, cookie);
    });
  }
}
