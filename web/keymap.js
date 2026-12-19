// Keyboard layouts (#display=...&kbd=<layout>, display.js): the page sends the physical keys
// (KeyboardEvent.code) and the guest maps them with its own layout, the console's keymap (busybox
// loadkmap, Alpine's kbd-bkeymaps) and Weston's (xkb) both from the kernel command line's
// wasmvm.kbd= (build/demo-image.sh). Text the page types itself (the on-screen keyboard, the extra
// keys, main.js) goes through the same layout: each character to the key that types it there.
//
// LAYOUTS: per layout, 48 keys (TABLE_KEYS) of 3 characters each: the key alone, with Shift and with
// AltGr (a space: none, or a dead key). Made from xkeyboard-config 2.48 with libxkbcommon (the
// characters an xkb_state gives each key with no modifier, Shift, and the right Alt held), the
// layouts the console's keymaps of the same name are made from.

// The tables' keys, in their order (KeyboardEvent.code to evdev codes): ` 1-0 - = (row 1), q-p [ ]
// (2), a-l ; ' \ (3), the key left of z (102nd), z-m , . / (4).
const TABLE_KEYS = { Backquote: 41, Digit1: 2, Digit2: 3, Digit3: 4, Digit4: 5, Digit5: 6, Digit6: 7, Digit7: 8, Digit8: 9,
  Digit9: 10, Digit0: 11, Minus: 12, Equal: 13, KeyQ: 16, KeyW: 17, KeyE: 18, KeyR: 19, KeyT: 20, KeyY: 21, KeyU: 22,
  KeyI: 23, KeyO: 24, KeyP: 25, BracketLeft: 26, BracketRight: 27, KeyA: 30, KeyS: 31, KeyD: 32, KeyF: 33, KeyG: 34,
  KeyH: 35, KeyJ: 36, KeyK: 37, KeyL: 38, Semicolon: 39, Quote: 40, Backslash: 43, IntlBackslash: 86, KeyZ: 44, KeyX: 45,
  KeyC: 46, KeyV: 47, KeyB: 48, KeyN: 49, KeyM: 50, Comma: 51, Period: 52, Slash: 53 };
const KEY_ORDER = Object.values(TABLE_KEYS);

export const LAYOUTS = {
  us: "`~ 1! 2@ 3# 4$ 5% 6^ 7& 8* 9( 0) -_ =+ qQ wW eE rR tT yY uU iI oO pP [{ ]} aA sS dD fF gG hH jJ kK lL ;: '\" \\| <> zZ xX cC vV bB nN mM ,< .> /? ",
  gb: "`¬|1!¹2\"²3£³4$€5%½6^¾7&{8*[9(]0)}-_\\=+ qQ@wWſeE rR¶tTŧyY←uU↓iI→oOøpPþ[{ ]} aAæsSßdDðfFđgGŋhHħjJ kKĸlLł;: '@ #~ \\||zZ«xX»cC¢vV„bB“nN”mMµ,<•.>·/? ",
  de: " °′1!¹2\"²3§³4$¼5%½6&¬7/{8([9)]0=}ß?\\   qQ@wWſeE€rR¶tTŧzZ←uU↓iI→oOøpPþüÜ +*~aAæsSſdDðfFđgGŋhHħjJ kKĸlLłöÖ äÄ #'’<>|yY»xX«cC¢vV„bB“nN”mMµ,;·.:…-_–",
  ch: "§°¬1+|2\"@3*#4ç¼5%½6&¬7/|8(¢9)]0=}'?    qQ@wWſeE€rR¶tTŧzZ←uU↓iI→oOœpPþüè[ !]aAæsSßdDðfFđgGŋhHħjJ kKĸlLłöé äà{$£}<>\\yY«xX»cC¢vV„bB“nN”mMµ,;•.:·-_ ",
  fr: "²~¬&1¹é2~\"3#'4{(5[-6|è7`_8\\ç9^à0@)°]=+}aAæzZ«eE€rR¶tTŧyY←uU↓iI→oOøpPþ   $£¤qQ@sSßdDðfFđgGŋhHħjJ kKĸlLłmMµù% *µ <>|wWłxX»cC¢vV„bB“nN”,? ;.•:/·!§ ",
  be: "²³¬&1|é2@\"3#'4¼(5½§6^è7{!8[ç9{à0})°\\-_ aA@zZſeE€rR¶tTŧyY←uU↓iI→oOœpPþ  [$*]qQæsSßdDðfFđgGŋhHħjJ kKĸlLłmM ù% µ£ <>\\wW«xX»cC¢vV„bB“nN”,? ;.•:/·=+ ",
  es: "ºª\\1!|2\"@3·#4$~5%½6&¬7/{8([9)]0=}'?\\¡¿ qQ@wWſeE€rR¶tTŧyY←uU↓iI→oOøpPþ  [+*]aAæsSßdDðfFđgGŋhHħjJ kKĸlLłñÑ   {çÇ}<>|zZ«xX»cC¢vV„bB“nN”mMµ,;•.:·-_ ",
  it: "\\|¬1!¹2\"²3£³4$¼5%½6&¬7/{8([9)]0=}'?`ì^~qQ@wWſeE€rR¶tTŧyY←uU↓iI→oOøpPþèé[+*]aAæsSßdDðfFđgGŋhHħjJ kKĸlLłòç@à°#ù§ <>«zZ«xX»cC¢vV“bB”nNñmMµ,; .:·-_ ",
  pt: "\\|¬1!¹2\"@3#£4$§5%½6&¬7/{8([9)]0=}'?\\«» qQ@wWſeE€rR¶tTŧyY←uU↓iI→oOøpPþ+*    aAæsSßdDðfFđgGŋhHħjJ kKĸlLłçÇ ºª    <>\\zZ«xX»cC¢vV„bB“nN”mMµ,;•.:·-_ ",
  nl: "@§¬1!¹2\"²3#³4$¼5%½6&¾7_£8({9)}0'°/?\\°  qQ@wWſeE€rR¶tTþyYÿuUüiIïoOòpP¶  ~*| aAásSßdDðfFªgGŋhHħjJ kKĸlLł+±   '<> ][|zZ«xX»cC¢vV“bB”nNñmMμ,;¸.:·-=­",
  se: "§½¶1!¡2\"@3#£4¤$5%€6&¥7/{8([9)]0=}+?\\  ±qQωwWσeE€rR®tTþyY←uU↓iI→oOœpPπåÅ    aAªsSßdDðfFđgGŋhHħjJ kKĸlLłöÖøäÄæ'*´<>|zZ«xX»cC©vV„bB“nN”mMµ,; .:·-_ ",
  no: "|§¦1!¡2\"@3#£4¤$5%½6&¥7/{8([9)]0=}+?±\\  qQ@wWſeE€rR®tTþyY←uU↓iI→oOœpPπåÅ    aAªsSßdDðfFđgGŋhHħjJ kKĸlLłøØ æÆ '* <>½zZ«xX»cC©vV„bB“nN”mMµ,; .:…-_–",
  dk: "½§¾1!¡2\"@3#£4¤$5%½6&¥7/{8([9)]0=}+?±  |qQ@wWſeE€rR®tTþyY←uU↓iI→oOœpPþåÅ    aAªsSßdDðfFđgGŋhHħjJ kKĸlLłæÆ øØ '* <>\\zZ«xX»cC©vV„bB“nN”mMµ,; .:·-_ ",
  pl: "`~¬1!≠2@²3#³4$¢5%€6^½7&§8*·9(«0)»-_–=+ qQπwWœeEęrR©tTßyY←uU↓iI→oOópPþ[{ ]} aAąsSśdDðfFægGŋhH’jJəkK…lLł;: '\" \\| <>|zZżxXźcCćvV„bB”nNńmMµ,<≤.>≥/? ",
  cz: "; `+1!ě2@š3#č4$ř5%ž6^ý7&á8*í9{é0}=%\\   qQ\\wW|eE€rR¶tTŧzZ←uU↓iI→oOøpPþú/[)(]aA~sSđdDĐfF[gG]hH`jJ'kKłlLŁů\"$§!' '\\\\|/yY°xX#cC&vV@bB{nN}mM^,?<.:>-_*",
  sk: "; `+1!ľ2@š3#č4$ť5%ž6^ý7&á8*í9{é0}=%\\   qQ\\wW|eE€rR¶tTŧzZ←uU↓iI→oOøpPþú/[ä(]aA~sSđdDĐfF[gG]hH`jJ'kKłlLŁô\"$§!'ň)\\\\|/yY°xX#cC&vV@bB{nN}mM^,?<.:>-_*",
  hu: "0§¬1'~2\" 3+^4! 5% 6/ 7=`8( 9) öÖ üÜ óÓ qQ\\wW|eEÄrR¶tTŧzZ–uU€iIÍoO„pP”őŐ÷úÚ×aAäsSđdDĐfF[gG]hHħjJíkKłlLŁéÉ$áÁßűŰ¤íÍ<yY>xX#cC&vV@bB{nN}mM<,?;.:>-_*",
  ro: "`~ 1! 2@ 3# 4$ 5% 6^ 7& 8* 9( 0) -_ =+ qQâwWßeE€rR tTțyY uU iIîoO pP§[{„]}”aAăsSșdDđfF gG hH jJ kK lLł;: '\" \\| \\||zZ xX cC©vV bB nN mM ,<«.>»/? ",
};

// LAYOUTS' names (the Settings panel, settings.js).
export const LAYOUT_NAMES = { us: 'English (US)', gb: 'English (UK)', de: 'German', ch: 'Swiss German', fr: 'French',
  be: 'Belgian', es: 'Spanish', it: 'Italian', pt: 'Portuguese', nl: 'Dutch', se: 'Swedish', no: 'Norwegian', dk: 'Danish',
  pl: 'Polish', cz: 'Czech', sk: 'Slovak', hu: 'Hungarian', ro: 'Romanian' };

// The layout `kbd` (a layout of LAYOUTS, or <layout>-<variant> of the guest's: its text goes by the
// layout's table) as its characters' keys: character -> [evdev code, Shift, AltGr]. The key alone
// wins over Shift, Shift over AltGr; a character it doesn't have isn't there. Unknown layouts: us.
const cache = new Map();
export function layoutChars(kbd = 'us') {
  const name = LAYOUTS[kbd.split('-')[0]] ? kbd.split('-')[0] : 'us';
  let chars = cache.get(name);
  if (chars) return chars;
  chars = new Map();
  const table = LAYOUTS[name];
  for (let level = 0; level < 3; level++) {
    KEY_ORDER.forEach((code, i) => {
      const ch = table[i * 3 + level];
      if (ch !== ' ' && !chars.has(ch)) chars.set(ch, [code, level === 1, level === 2]);
    });
  }
  cache.set(name, chars);
  return chars;
}

// A kbd= value: a layout of LAYOUTS or one of the guest's xkb layouts, with an optional variant
// (hu, de, de-nodeadkeys), as the console's keymap file and Weston's xkb names take it.
export function validKbd(kbd) {
  return /^[a-z]{2,6}(-[a-z0-9_]{1,32})?$/.test(kbd);
}

// The page's own keyboard's layout as one of LAYOUTS, from Chrome's Keyboard API (what each key
// types alone), or null where it isn't (other browsers, phones) or no layout matches it.
export async function detectKbd() {
  let map;
  try {
    map = await Promise.race([navigator.keyboard?.getLayoutMap?.(), new Promise((r) => setTimeout(r, 1000))]);
  } catch {
    return null;
  }
  if (!map?.size) return null;
  let best = null;
  let bestScore = 0;
  for (const [name, table] of Object.entries(LAYOUTS)) {
    let score = 0;
    let keys = 0;
    Object.keys(TABLE_KEYS).forEach((key, i) => {
      const ch = map.get(key);
      if (ch === undefined) return;
      keys++;
      if (ch === table[i * 3]) score++;
    });
    // The letters and digits, and most of the rest (dead keys count as a miss).
    if (keys >= 40 && score >= keys - 4 && score > bestScore) [best, bestScore] = [name, score];
  }
  return best;
}
