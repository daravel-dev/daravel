### Fixed

- Validation messages name a field by the application's translation line `validation.attributes.<field>` (the `attributes` array of Laravel's `lang/<locale>/validation.php`, registered with `withTranslations`), which the validator never read: after the `attributes:` argument of `request.validate`, `Validator` and `FormRequest.attributes()` and before the field's own name, for the field's key (`items.0.price`) and then its rule key (`items.*.price`), in the request's locale and then in the fallback locale. The other fields a message names (`:other` of `same` and `required_if`, `:values` of `required_with`, `:date` of `after`, the list of `in_array`) are named the same way, and a line is looked up once per validation run however many rules fail on its field. Three things stay different from Laravel 13 and are listed in the validation guide: a key with `*` counts only when it is the rule key, a line missing in the locale is taken from the fallback locale line by line, and a field without a name is shown as written with `_` as spaces (#489).

### Changed

- A custom attribute name given both for a field of a wildcard rule and for its rule key (`attributes: {'items.0.price': 'first price', 'items.*.price': 'price'}`) is taken from the field's own key first, as Laravel does and as the `:other` of a rule already did; the rule key won before. A custom name that is empty or `'0'` counts as not given, as in Laravel, whose `getDisplayableAttribute` takes a name only when PHP reads it as true: the translation line or the field's own name is shown instead of nothing.

### Upgrade notes

- An application that already registers `validation.attributes` lines, for example copied from a Laravel `lang` directory, now sees those names in its validation messages (the `errors` and `message` of a 422 body) wherever no `attributes:` argument names the field; a test or a client that compares the message text with the field's raw name needs the new text. An application without such lines sees no change, except for the two cases under Changed.
