import 'package:daravel/daravel.dart';

/// What `model_type` holds for the model stored as [type], an alias of
/// [Relation.morphMap] or a morph class: the alias first, which is what
/// Laravel writes (`getMorphClass`), then the class, which rows from before
/// the application mapped one hold.
List<String> morphTypesOf(String type) {
  final mapped = Relation.morphedModel(type);
  return {
    for (final MapEntry(:key, :value) in Relation.morphMap().entries)
      if (mapped == null
          ? value().morphClass == type
          : identical(value(), mapped))
        key,
    mapped?.morphClass ?? type,
  }.toList();
}
