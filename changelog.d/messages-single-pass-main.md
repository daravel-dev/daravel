### Fixed

- The placeholders of a validation message are replaced in one pass over the template; text that a replaced value brings in is not read for placeholders again. `:attribute` is replaced first and then each parameter of the rule in its order, as before, and each is looked for in the text of the template only. Before, every replacement ran over the whole message so far, the values already put in included, so text such as `:other` inside an attribute name, a custom attribute name or a parameter value was replaced as well.

### Upgrade notes

- In a validation message, an attribute name, a custom attribute name (`attributes`) or a value that itself contains text such as `:other` is shown as it is, where that text used to be replaced by the value of the placeholder it names. A custom message in which a value completed a placeholder together with the text next to it (`::attribute` for an attribute named `other`) shows that text as written, too. Rules, message templates, the order of the placeholders and every other message are unchanged. No public name is added.
