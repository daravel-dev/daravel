### Fixed

- Mail: `<x-mail::button url='https://...' color='success'>` works with single quotes, as in Blade. The button had no address (`href="#"`), and the text part of the mail left it out.
