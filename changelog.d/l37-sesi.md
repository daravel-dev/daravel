### Upgrade notes

- `daravel_session`: `session.previousUrl` has the query string of the page now (`https://shop.test/search?page=2`); code that compares it with a path should take `Uri.parse(url).path`.
- `daravel_session`: a number in a dotted session key is a place in a list, as in Laravel: `session.put('cart.0.qty', 2)` on a list changes its first item, where it put a map with that one entry in the place of the whole list.

### Fixed

- `daravel_session`: a `*` anywhere in a pattern of `withSession(csrfExcept: ...)` stands for any text (`shops/*/webhook`), a slash at its end does not count, and a pattern can be a whole URL (`https://shop.test/webhooks/*`), as in Laravel. Only a `*` at the end worked; the others left the webhook with a `419`.
- `daravel_session`: a session in the table or in a file whose bytes are no UTF-8 starts empty, as any other that cannot be read. PHP stores one when `substr()` cut a character in half, and every request of that visitor was a `500` until their session ended.
- `daravel_session`: a sweep of the expired sessions that fails (a deadlock, a lock that takes too long) is logged as a warning and no longer fails the request that won the lottery. Its route had run, but it got a `500` and its session was not saved: a login was lost, and a client that sent the order again on a `503` had it twice.
- `daravel_session`: `session.previousUrl`, where `Response.back` and a failed validation go when the browser sends no `Referer`, holds the query of the page, as Laravel's: a form on `/search?q=shoes&page=2` led back to `/search`. A page that the browser only fetches ahead no longer counts when it says so with `Sec-Purpose` (Firefox, Chrome) or `X-Moz`, or in capitals.
- `daravel_session`: `session.remember('visits', () => 1)` puts the value when the session holds null there, as Laravel does; it failed with a `TypeError`.
- `daravel_session`: `session.old('user.name')` and `session.old('items.0.qty')` read the field of a nested form, as Laravel's `old()` does. They were always null, so such a field came back empty after a failed validation.
- `daravel_session`: flash data and lists that a Laravel application on the same sessions left with a gap in their numbers are read as such. A message flashed there stayed in the session for ever, shown on every page, when Laravel had kept or reflashed another one twice, and `session.push()` onto a list from which PHP had unset an item threw the others away.
- `daravel_session`: a dotted session key with a number in it reads, changes and forgets the item of a list (`session.get('cart.0.qty')`, `put('cart.0.qty', 2)`, `forget('cart.0')`), as Laravel's `Arr` does. `get` and `has` found nothing there, `forget` did nothing, and `put` threw the other items of the list away. A list whose item is taken out keeps the numbers of the others, as PHP's `unset` does.
