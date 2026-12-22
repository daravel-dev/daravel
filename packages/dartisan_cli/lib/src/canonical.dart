/// [value] with every map's keys sorted, so the JSON is byte-for-byte stable.
@Deprecated(
  'Was part of dartisan daragic:export, removed in 1.31, and nothing in '
  'dartisan_cli uses it. Copy it when you need it. Will be removed in a '
  'later 1.x minor release.',
)
Object? canonical(Object? value) => switch (value) {
  final Map<Object?, Object?> map => {
    for (final key in (map.keys.map((k) => '$k').toList()..sort()))
      key: canonical(map[key]),
  },
  final Iterable<Object?> list => [for (final item in list) canonical(item)],
  _ => value,
};
