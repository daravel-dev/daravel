### Upgrade notes

- `daravel_session`: a number in a dotted session key is a place in a list, as in Laravel: `session.put('cart.0.qty', 2)` on a list changes its first item, where it put a map with that one entry in the place of the whole list.

### Fixed

- `daravel_session`: `session.remember('visits', () => 1)` puts the value when the session holds null there, as Laravel does; it failed with a `TypeError`.
- `daravel_session`: `session.old('user.name')` and `session.old('items.0.qty')` read the field of a nested form, as Laravel's `old()` does. They were always null, so such a field came back empty after a failed validation.
- `daravel_session`: flash data and lists that a Laravel application on the same sessions left with a gap in their numbers are read as such. A message flashed there stayed in the session for ever, shown on every page, when Laravel had kept or reflashed another one twice, and `session.push()` onto a list from which PHP had unset an item threw the others away.
- `daravel_session`: a dotted session key with a number in it reads, changes and forgets the item of a list (`session.get('cart.0.qty')`, `put('cart.0.qty', 2)`, `forget('cart.0')`), as Laravel's `Arr` does. `get` and `has` found nothing there, `forget` did nothing, and `put` threw the other items of the list away. A list whose item is taken out keeps the numbers of the others, as PHP's `unset` does.
