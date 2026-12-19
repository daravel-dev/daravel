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
          if (savedMediaId(item) != savedMediaId(media)) item,
        media,
      ]),
    );
  }
}

/// The id of the row [media] was read or last saved as
/// ([Model.keyForSaveQuery]): the row its delete removes.
int savedMediaId(Media media) => (media.keyForSaveQuery! as num).toInt();

/// Takes the media [ids] (of the rows they were read as) out of [owner]'s
/// loaded `media` relation.
void forgetLoadedMedia(Model owner, Set<int> ids) {
  final loaded = loadedMedia(owner);
  if (loaded != null && ids.isNotEmpty) {
    owner.setRelation(
      mediaRelationName,
      ModelCollection<Media>([
        for (final item in loaded)
          if (!ids.contains(savedMediaId(item))) item,
      ]),
    );
  }
}
