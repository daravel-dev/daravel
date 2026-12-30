import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What `unique()` counts across. A generated factory is a function that
/// makes a new [Faker] on each call.
void main() {
  test('two fakers do not give the same unique value', () {
    final values = [for (var i = 0; i < 50; i++) Faker().unique()];
    expect(values.toSet(), hasLength(50));
  });

  test('nor the same user name, email or URL', () {
    // More than there are names to pick from.
    final values = [
      for (var i = 0; i < 3000; i++) ...[
        Faker().userName(),
        Faker().email(),
        Faker().url(),
      ],
    ];
    expect(values.toSet(), hasLength(values.length));
  });

  test('a seeded one is repeatable, whatever others did', () {
    List<Object> values() {
      final faker = Faker(seed: 7);
      return [faker.email(), faker.unique(), faker.url()];
    }

    final first = values();
    Faker().unique();
    expect(values(), first);
  });
}
