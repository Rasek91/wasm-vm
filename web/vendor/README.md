# Vendored third-party code

| file | from |
|---|---|
| `xterm.mjs` | `lib/xterm.mjs` (the ESM build) of `@xterm/xterm` 6.0.0 |
| `xterm.css` | `css/xterm.css` of `@xterm/xterm` 6.0.0 |
| `LICENSE` | `LICENSE` of `@xterm/xterm` 6.0.0 (MIT) |

Source: https://registry.npmjs.org/@xterm/xterm/-/xterm-6.0.0.tgz
(integrity `sha512-TQwDdQGtwwDt+2cgKDLn0IRaSxYu1tSUjgKarSDkUM0ZNiSRXFpjxEsvc/Zgc5kq5omJ+V0a8/kIM2WD3sMOYg==`).
The files are unmodified. The source map that `xterm.mjs` names on its last line is not
vendored; browsers only fetch it with the developer tools open.

Update: `npm pack @xterm/xterm@<version>` outside the repo, copy the three files, update this file.
