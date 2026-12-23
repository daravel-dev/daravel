### Fixed

- `keepOriginalImageFormat()` of a media conversion writes PNG for a PNG and GIF for a GIF. The file was named `photo-thumb.png` but held a JPEG (without transparency), or the bytes of the conversion's `format()`. Run `dartisan media:regenerate` to make existing ones again.
