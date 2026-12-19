/// One input with its rules, custom messages and custom attribute names.
typedef SeedCase = ({
  Map<String, Object?> data,
  Map<String, Object> rules,
  Map<String, String> messages,
  Map<String, String> attributes,
});

/// Inputs and rules written to put the paths of the validator to the test:
/// keys that hold a dot, an asterisk, a backslash or nothing, keys that look
/// like an index, rule keys with `\.`, and the rules that name another
/// field or leave one out. `input_path_differential_test.dart` runs each
/// one as it is and with changes.
List<SeedCase> inputPathSeedCases() => [
  (
    data: <String, Object?>{
      'items': <String, Object?>{
        'a.b': <String, Object?>{'role': 'admin'},
      },
    },
    rules: <String, Object>{'items.*.role': 'in:member'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <String, Object?>{
        'a.b': <String, Object?>{'role': 'member'},
        'c*d': <String, Object?>{'role': 'member'},
      },
    },
    rules: <String, Object>{'items.*.role': 'in:member'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <String, Object?>{
        '*': <String, Object?>{'role': 'admin'},
        'x': <String, Object?>{'role': 'member'},
      },
    },
    rules: <String, Object>{'items.*.role': 'in:member'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a.b': 'x'},
    rules: <String, Object>{'*': 'integer'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'a.b': 'x',
      'a': <String, Object?>{'b': 7},
    },
    rules: <String, Object>{'a.b': 'string'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'a.b': 'x',
      'a': <String, Object?>{'b': 7},
    },
    rules: <String, Object>{'a\\.b': 'integer'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'a.b': <String, Object?>{'c.d': 1},
    },
    rules: <String, Object>{'a\\.b.c\\.d': 'string'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'a.b': <String, Object?>{'c': 1},
    },
    rules: <String, Object>{'a\\.b.*': 'string'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <String, Object?>{
        'k.1': <String, Object?>{'v': 1},
        'k': <String, Object?>{
          '1': <String, Object?>{'v': 's'},
        },
      },
    },
    rules: <String, Object>{'items.*.v': 'string'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <String, Object?>{
        'k.1': <String, Object?>{'v': 1},
      },
    },
    rules: <String, Object>{'items.*.*.v': 'string'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'x*y': 1},
    rules: <String, Object>{'x*y': 'string'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'xAy': 1, 'x*y': 2},
    rules: <String, Object>{'x*y': 'string'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a*': 1},
    rules: <String, Object>{'a\\*': 'string'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'a\\': <String, Object?>{'b': 1},
    },
    rules: <String, Object>{'a\\.b': 'string'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a\\.b': 1},
    rules: <String, Object>{'a\\\\.b': 'string'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      '': <String, Object?>{'role': 'admin'},
    },
    rules: <String, Object>{'*.role': 'in:member'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'': 'x'},
    rules: <String, Object>{'': 'integer'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'a': <String, Object?>{'': 'x'},
    },
    rules: <String, Object>{'a.': 'integer'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      '': <String, Object?>{'': 'x'},
    },
    rules: <String, Object>{'.': 'integer'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'a': <String, Object?>{
        '': <String, Object?>{'b': 'x'},
      },
    },
    rules: <String, Object>{'a..b': 'integer'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'a': <String, Object?>{
        '': <String, Object?>{'b': 'x'},
      },
    },
    rules: <String, Object>{'a.*.b': 'integer'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <String, Object?>{
        '0': 'a',
        '01': 'b',
        '1.5': 'c',
        '-1': 'd',
        ' 1': 'e',
      },
    },
    rules: <String, Object>{'items.*': 'integer'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <Object?>['a', 'b'],
    },
    rules: <String, Object>{'items.01': 'required'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <Object?>['a', 'b'],
    },
    rules: <String, Object>{'items.-1': 'required', 'items.-1.*': 'string'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <Object?>['a', 'b'],
    },
    rules: <String, Object>{'items.1': 'integer', 'items. 1': 'required'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <String, Object?>{'1': 'a', '0': 'b'},
    },
    rules: <String, Object>{'items.*': 'string'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <String, Object?>{'5': 'a'},
    },
    rules: <String, Object>{'items.*': 'string'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'1.5': 'x'},
    rules: <String, Object>{'1\\.5': 'integer'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      '1': <String, Object?>{'5': 'x'},
    },
    rules: <String, Object>{'1.5': 'integer'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a.b': '1', 'x': null},
    rules: <String, Object>{'x': 'required_if:a\\.b,1'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'a': <String, Object?>{'b': '1'},
      'a.b': '0',
      'x': null,
    },
    rules: <String, Object>{'x': 'required_if:a.b,1'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a.b': '1', 'x': '2'},
    rules: <String, Object>{'x': 'same:a\\.b'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a.b': '1', 'x': '2'},
    rules: <String, Object>{'x': 'numeric|gt:a\\.b'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a.b': '1'},
    rules: <String, Object>{'x': 'required_with:a\\.b'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <String, Object?>{
        'k.1': <String, Object?>{'on': '1', 'note': null},
      },
    },
    rules: <String, Object>{'items.*.note': 'required_if:items.*.on,1'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <String, Object?>{
        '*': <String, Object?>{'on': '1', 'note': null},
        'x': <String, Object?>{'on': '0', 'note': null},
      },
    },
    rules: <String, Object>{'items.*.note': 'required_if:items.*.on,1'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a.b': 's', 'a.b_confirmation': 't'},
    rules: <String, Object>{'a\\.b': 'confirmed'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <String, Object?>{
        'k.1': <String, Object?>{'p': 's', 'p_confirmation': 't'},
      },
    },
    rules: <String, Object>{'items.*.p': 'confirmed'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a': 'x'},
    rules: <String, Object>{'a': 'exclude', 'b': 'required_with:a'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a': 'x', 'b': 'x'},
    rules: <String, Object>{'a': 'exclude', 'b': 'same:a'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a': 'x'},
    rules: <String, Object>{'b': 'required_with:a', 'a': 'exclude'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'a': <String, Object?>{'b': 1},
      'c': 'x',
    },
    rules: <String, Object>{'a': 'exclude', 'a.b': 'string', 'c': 'string'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'a': <String, Object?>{'b': 1},
    },
    rules: <String, Object>{'a.b': 'exclude', 'a': 'array'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <Object?>[
        <String, Object?>{'kind': 'a', 'qty': 1},
        <String, Object?>{'kind': 'b', 'qty': 2},
      ],
    },
    rules: <String, Object>{
      'items.*.kind': 'required',
      'items.*.qty': 'exclude_if:items.0.kind,a',
    },
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <Object?>['a', 'b', 'c'],
    },
    rules: <String, Object>{'items.1': 'exclude', 'items.*': 'string'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a.b': 'x', 'c': 'y'},
    rules: <String, Object>{'a\\.b': 'exclude', 'c': 'string'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'a.b': 'x',
      'a': <String, Object?>{'b': 'z'},
    },
    rules: <String, Object>{'a\\.b': 'exclude', 'a.b': 'string'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a': 'x', 'a.b': 'y'},
    rules: <String, Object>{'a': 'exclude', 'a\\.b': 'string'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <String, Object?>{
        'k.1': <String, Object?>{'t': 'free', 'p': 5},
      },
    },
    rules: <String, Object>{'items.*.p': 'exclude_if:items.*.t,free|integer'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <String, Object?>{
        'k.1': <String, Object?>{'t': 'x', 'p': 5},
      },
    },
    rules: <String, Object>{
      'items.*.p': 'exclude_unless:items.*.t,free|integer',
    },
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a.b': '1', 'p': 5},
    rules: <String, Object>{'p': 'exclude_with:a\\.b|integer'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'p': 5},
    rules: <String, Object>{'p': 'exclude_without:a\\.b|integer'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a.b': '1', 'p': 5},
    rules: <String, Object>{'p': 'exclude_without:a\\.b|integer'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <Object?>[
        <String, Object?>{'id': 1, 'skip': '1'},
        <String, Object?>{'id': 1, 'skip': '0'},
        <String, Object?>{'id': 1, 'skip': '0'},
      ],
    },
    rules: <String, Object>{'items.*.id': 'exclude_if:items.*.skip,1|distinct'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'ids': <Object?>[1, 2],
      'pick': 2,
    },
    rules: <String, Object>{'ids.1': 'exclude', 'pick': 'in_array:ids.*'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'a.b': 5,
      'a': <String, Object?>{
        'b': <Object?>[1],
      },
    },
    rules: <String, Object>{'a.b': 'distinct'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <String, Object?>{
        'k.1': <String, Object?>{'id': 1},
        'k': <String, Object?>{
          '1': <String, Object?>{'id': 1},
        },
      },
    },
    rules: <String, Object>{'items.*.id': 'distinct'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'allowed': <String, Object?>{
        'ids': <Object?>[1, 2],
      },
      'allowed.ids.9': 7,
      'pick': 7,
    },
    rules: <String, Object>{'pick': 'in_array:allowed.ids.*'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'allowed.ids': <Object?>[7],
      'pick': 7,
    },
    rules: <String, Object>{'pick': 'in_array:allowed.ids.*'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'allowed.ids': <Object?>[7],
      'pick': 7,
    },
    rules: <String, Object>{'pick': 'in_array:allowed\\.ids.*'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'allowed.ids': <Object?>[7],
      'pick': 7,
    },
    rules: <String, Object>{'pick': 'in_array:allowed*'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'a': <String, Object?>{'k.1': 1, 'n*': 2},
      'list': <Object?>[
        <String, Object?>{'k.1': 1, 'n*': 2},
      ],
    },
    rules: <String, Object>{'a': 'in_array:list.*'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <Object?>[
        <String, Object?>{'k.1': 1},
        <String, Object?>{'k.1': 1},
      ],
    },
    rules: <String, Object>{'items.*': 'distinct'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'meta': <String, Object?>{'a.b': 1, 'c*': 2},
    },
    rules: <String, Object>{
      'meta': <Object>['required_array_keys:a.b,c*', 'array:a.b,c*'],
    },
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'a': <String, Object?>{'k.1': 1, 'n*': 2},
      'b': <String, Object?>{'k.1': 1, 'n*': 2},
    },
    rules: <String, Object>{'a': 'same:b'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'b': <String, Object?>{'k.1': 1},
    },
    rules: <String, Object>{'a': 'required_if:b,k.1'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a.b': null},
    rules: <String, Object>{'a\\.b': 'required'},
    messages: <String, String>{'a.b.required': 'M1'},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a.b': null},
    rules: <String, Object>{'a\\.b': 'required'},
    messages: <String, String>{'a\\.b.required': 'M2'},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a.b': null},
    rules: <String, Object>{'a\\.b': 'required'},
    messages: const <String, String>{},
    attributes: <String, String>{'a.b': 'N1'},
  ),
  (
    data: <String, Object?>{'a.b': null},
    rules: <String, Object>{'a\\.b': 'required'},
    messages: const <String, String>{},
    attributes: <String, String>{'a\\.b': 'N2'},
  ),
  (
    data: <String, Object?>{
      'items': <String, Object?>{
        'k.1': <String, Object?>{'v': null},
      },
    },
    rules: <String, Object>{'items.*.v': 'required'},
    messages: <String, String>{'items.*.v.required': 'M'},
    attributes: <String, String>{'items.*.v': 'item value'},
  ),
  (
    data: <String, Object?>{
      'items': <String, Object?>{
        'k.1': <String, Object?>{'v': null},
      },
    },
    rules: <String, Object>{'items.*.v': 'required'},
    messages: const <String, String>{},
    attributes: <String, String>{'items.k.1.v': 'named'},
  ),
  (
    data: <String, Object?>{
      'items': <String, Object?>{
        'fooBar.x_y': <String, Object?>{'v': null},
      },
    },
    rules: <String, Object>{'items.*.v': 'required'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <String, Object?>{
        ':other': <String, Object?>{'v': null, 'w': '1'},
      },
    },
    rules: <String, Object>{'items.*.v': 'required_if:items.*.w,1'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <String, Object?>{
        'k.1': <String, Object?>{'v': 1, 'extra': 2},
      },
    },
    rules: <String, Object>{'items': 'array', 'items.*.v': 'integer'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'a.b': <String, Object?>{'c': 1, 'd': 2},
    },
    rules: <String, Object>{'a\\.b': 'array', 'a\\.b.c': 'integer'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a': 'x', 'b': null},
    rules: <String, Object>{'a': 'exclude', 'b': 'required_without:a'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a': 'x', 'b': 'y'},
    rules: <String, Object>{'a': 'exclude', 'b': 'different:a'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'a': <String, Object?>{'b': 'x'},
      'c': null,
    },
    rules: <String, Object>{'a.b': 'exclude', 'c': 'required_without:a.b'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{
      'items': <Object?>[
        <String, Object?>{'skip': '1', 'id': 5},
        <String, Object?>{'skip': '0', 'id': 5},
      ],
      'pick': 5,
    },
    rules: <String, Object>{
      'items.*.id': 'exclude_if:items.*.skip,1',
      'pick': 'in_array:items.*.id',
    },
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a': 'x', 'b': null},
    rules: <String, Object>{'b': 'required_without:a', 'a': 'exclude'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a': 'x'},
    rules: <String, Object>{'a': 'exclude|integer'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
  (
    data: <String, Object?>{'a': 'x'},
    rules: <String, Object>{'a': 'integer|exclude'},
    messages: const <String, String>{},
    attributes: const <String, String>{},
  ),
];
