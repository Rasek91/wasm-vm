# Vendored third-party code

| file | from |
|---|---|
| `xterm.mjs` | `lib/xterm.mjs` (the ESM build) of `@xterm/xterm` 6.0.0 |
| `xterm.css` | `css/xterm.css` of `@xterm/xterm` 6.0.0 |
| `LICENSE` | `LICENSE` of `@xterm/xterm` 6.0.0 (MIT) |
| `coi-serviceworker.js` | `coi-serviceworker.js` of `coi-serviceworker` 0.1.7 |
| `LICENSE.coi-serviceworker` | `LICENSE` of `coi-serviceworker` 0.1.7 (MIT) |

Source: https://registry.npmjs.org/@xterm/xterm/-/xterm-6.0.0.tgz
(integrity `sha512-TQwDdQGtwwDt+2cgKDLn0IRaSxYu1tSUjgKarSDkUM0ZNiSRXFpjxEsvc/Zgc5kq5omJ+V0a8/kIM2WD3sMOYg==`).
The files are unmodified. The source map that `xterm.mjs` names on its last line is not
vendored; browsers only fetch it with the developer tools open.

Update: `npm pack @xterm/xterm@<version>` outside the repo, copy the three files, update this file.

coi-serviceworker (https://github.com/gzuidhof/coi-serviceworker) makes the page cross-origin
isolated on hosts that can't send COOP/COEP headers (GitHub Pages): a service worker adds them to
every response, then the page reloads once. A service worker only controls pages at or below its
own directory, so `zig build` also installs it as `zig-out/web/coi-serviceworker.js`, next to
`index.html`; with `wasm-vm serve` the page is isolated already and the script does nothing.
index.html sets `window.coi = { coepCredentialless: () => false }` before it loads, so the worker
sends `COEP: require-corp` in every browser: the script's default for those that aren't Chrome or
Firefox, `credentialless`, isn't in Safari, which then loses the isolation from the second visit on.
Source: https://registry.npmjs.org/coi-serviceworker/-/coi-serviceworker-0.1.7.tgz
(integrity `sha512-bjSUqEngCPOkErY2vbyWsaIGCNRODYzlNycaREVw5s12/C8SM+RnRUUeX6pZbTtov6C52ZLY/+tvHK+BDxuUuA==`),
`coi-serviceworker.js` sha256 `d12bd536e27e39a773d7dc7adb1a1167d24002293e97ac81c995fb00cf8d4d5a`,
`LICENSE` sha256 `3ee2c88cec9f3036fd4b0cba94e94485bb8b4673be7b8e0f3b1496c5baff75cb`. Unmodified.
