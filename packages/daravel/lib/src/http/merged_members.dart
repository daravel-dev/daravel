/// [data] with [more] beside it: a map under a key of both is merged too, so
/// `additional({'meta': {...}})` adds to the `meta` of a paginator, as in
/// Laravel. Of any other value the one of [more] stays.
Map<String, Object?> mergedMembers(
  Map<String, Object?> data,
  Map<String, Object?> more,
) => <String, Object?>{
  ...data,
  for (final MapEntry(:key, :value) in more.entries)
    key: switch ((data[key], value)) {
      (final Map<String, Object?> old, final Map<String, Object?> added) =>
        mergedMembers(old, added),
      _ => value,
    },
};
