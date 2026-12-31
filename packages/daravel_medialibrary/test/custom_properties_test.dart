import 'package:daravel_medialibrary/daravel_medialibrary.dart';
import 'package:test/test.dart';

/// The custom properties of a media by a path with dots, as Spatie's go
/// through Laravel's `Arr` (`src/Illuminate/Collections/Arr.php`).
void main() {
  Media media(Map<String, Object?> properties) =>
      Media()..setAttr('custom_properties', properties);

  test('a path that is set is the one that is read', () {
    final photo = media({
      'crop': {'x': 1},
      'alt': 'A',
    });
    final before = photo.customProperties;
    photo
      ..setCustomProperty('crop.y', 2)
      ..setCustomProperty('author.name', 'B')
      ..setCustomProperty('alt.short', 'C');
    expect(photo.getCustomProperty('crop.y'), 2);
    expect(photo.hasCustomProperty('author.name'), isTrue);
    // As Laravel stores it on the same table.
    expect(photo.customProperties, {
      'crop': {'x': 1, 'y': 2},
      'alt': {'short': 'C'},
      'author': {'name': 'B'},
    });
    expect(before, {
      'crop': {'x': 1},
      'alt': 'A',
    });
  });

  test('a path that is forgotten takes nothing else along', () {
    final photo =
        media({
            'crop': {'x': 1, 'y': 2},
            'alt': 'A',
          })
          ..forgetCustomProperty('crop.x')
          ..forgetCustomProperty('alt.short')
          ..forgetCustomProperty('none.at.all');
    expect(photo.customProperties, {
      'crop': {'y': 2},
      'alt': 'A',
    });
  });

  test('a list keeps its other values', () {
    final photo = media({
      'tags': ['a', 'b'],
    })..setCustomProperty('tags.1', 'c');
    expect(photo.customProperties, {
      'tags': ['a', 'c'],
    });
    photo.setCustomProperty('tags.2', 'd');
    expect(photo.customProperties['tags'], ['a', 'c', 'd']);
  });

  test('a key with a dot of its own, as it was stored before, is found and '
      'changed', () {
    final photo = media({'crop.x': 1, 'none': null});
    expect(photo.getCustomProperty('crop.x'), 1);
    expect(photo.hasCustomProperty('crop.x'), isTrue);
    expect(photo.getCustomProperty('none', 'x'), 'x');
    expect(photo.hasCustomProperty('none'), isFalse);
    expect(photo.hasCustomProperty('crop'), isFalse);
    photo.setCustomProperty('crop.x', 2);
    expect(photo.getCustomProperty('crop.x'), 2);
    expect(photo.customProperties, {'crop.x': 2, 'none': null});
    photo.forgetCustomProperty('crop.x');
    expect(photo.customProperties, {'none': null});
  });
}
