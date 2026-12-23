### Fixed

- `mailPanel` escapes the HTML in what it is given, as the guide says and as `mailButton` does; markdown in it still works, in code too.
- A blank line in the label or the URL of a mail button stays in the button, and one in a code block of a panel stays in the panel; what followed it was read as markdown of the message.

### Upgrade notes

- Breaking: HTML given to `mailPanel`, a `mailButton` included, is shown as text. For HTML or a component in a panel, write `<x-mail::panel>…</x-mail::panel>` around it.
