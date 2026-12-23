### Upgrade notes

- Breaking: `assertRedirect('/login')` in a test fails for a 3xx without a `Location` header. It passed when the page asked for was `/login` itself. `assertRedirect()` without a path asks for the status only, as before.
