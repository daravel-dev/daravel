### Fixed

- Validation: `distinct` compares the values below an empty key too, as Laravel does since 12.75: `{"items": {"": {"tags": ["a", "a"]}}}` passed `items.*.tags.*`.
