import 'package:daravel/daravel.dart';

import 'media.dart';

/// The name of the relation [InteractsWithMedia] reads when it is loaded.
const String mediaRelationName = 'media';

/// [owner]'s loaded `media` relation, or null when it is not loaded or
/// holds something other than [Media] (a relation of that name the media
/// library did not declare): the reads then query. An empty one is read
/// only when it is a list of [Media] or the model declares `media` as a
/// relation to [Media]: an empty relation to other models says nothing
/// of the model's files.
List<Media>? loadedMedia(Model owner) {
  if (!owner.relationLoaded(mediaRelationName)) {
    return null;
  }
  final value = owner.related<Object?>(mediaRelationName);
  if (value is! List) {
    return null;
  }
  if (value.isEmpty) {
    final declared = owner.modelDefinition.relation(mediaRelationName);
    return value is List<Media> || declared?.related is ModelDefinition<Media>
        ? <Media>[]
        : null;
  }
  return value.every((item) => item is Media)
      ? [for (final item in value) item as Media]
      : null;
}

/// Puts [media] in [owner]'s loaded `media` relation, in place of the
/// instance it had of the same row.
void rememberLoadedMedia(Model owner, Media media) {
  final loaded = loadedMedia(owner);
  if (loaded != null) {
    owner.setRelation(
      mediaRelationName,
      ModelCollection<Media>([
        for (final item in loaded)
          // One saved with an id that is no whole number is not this row.
          if (_wholeId(item.keyForSaveQuery) != savedMediaId(media)) item,
        media,
      ]),
    );
  }
}

/// The id of the row [media] was read or last saved as
/// ([Model.keyForSaveQuery]): the row its delete removes. A [StateError]
/// when that key is not a whole number (`23.0` is `23`) a double holds
/// exactly, nor an integer's own text (`'23'`, which a save that set it
/// keeps, as in Laravel; not `'023'` or `'+23'`), since the media's
/// directory is named by it.
int savedMediaId(Media media) =>
    _wholeId(media.keyForSaveQuery) ??
    (throw StateError(
      'Media [${media.keyForSaveQuery}] is not saved with a whole number id: '
      'its files cannot be found by it.',
    ));

int? _wholeId(Object? key) {
  if (key is int) {
    return key;
  }
  // Beyond 2^53 a double no longer holds every whole number.
  if (key is double &&
      key.abs() <= 9007199254740992 &&
      key == key.truncateToDouble()) {
    return key.toInt();
  }
  if (key is String) {
    final parsed = int.tryParse(key);
    if (parsed != null && '$parsed' == key) {
      return parsed;
    }
  }
  return null;
}

/// Takes the media [ids] (of the rows they were read as) out of [owner]'s
/// loaded `media` relation.
void forgetLoadedMedia(Model owner, Set<int> ids) {
  final loaded = loadedMedia(owner);
  if (loaded != null && ids.isNotEmpty) {
    owner.setRelation(
      mediaRelationName,
      ModelCollection<Media>([
        for (final item in loaded)
          // A media saved with an id that is not a whole number is no row
          // [ids] names: kept, as it was not deleted by it.
          if (!ids.contains(_wholeId(item.keyForSaveQuery))) item,
      ]),
    );
  }
}

final Expando<Model> _owners = Expando();

/// Remembers that [media] was read from [owner], whose attributes its
/// conversions may be defined by.
void rememberOwner(Media media, Model owner) => _owners[media] = owner;

/// The model of [rememberOwner], or null.
Model? rememberedOwner(Media media) => _owners[media];
