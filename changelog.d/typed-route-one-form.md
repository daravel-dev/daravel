### Upgrade notes

- Breaking: a route of `postValidated`, `putValidated`, `patchValidated` or `deleteValidated` refuses a form request of another class in `.validates(...)` with a `StateError` when it is registered. It took the place of the route's own, whose `authorize()` was then not asked, while the handler read the input as that of its own form. Give the form request to the route itself, with a handler of its input.
