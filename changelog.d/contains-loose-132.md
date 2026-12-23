### Upgrade notes

- Breaking: the `contains` rule compares as PHP's `in_array` does, which the guide promised: `contains:1` accepts `[true]`, `['01']` and `['1.0']`, while `contains:false` refuses `[false]` and `contains:null` refuses `[null]` (the text `'false'` counts as true in PHP). For a list of booleans write `contains:0` for false and `contains:1` for true.
