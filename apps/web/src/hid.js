const usages = {
  Enter: 0x28,
  Escape: 0x29,
  Backspace: 0x2a,
  Tab: 0x2b,
  Space: 0x2c,
  Minus: 0x2d,
  Equal: 0x2e,
  BracketLeft: 0x2f,
  BracketRight: 0x30,
  Backslash: 0x31,
  Semicolon: 0x33,
  Quote: 0x34,
  Backquote: 0x35,
  Comma: 0x36,
  Period: 0x37,
  Slash: 0x38,
  CapsLock: 0x39,
  PrintScreen: 0x46,
  ScrollLock: 0x47,
  Pause: 0x48,
  Insert: 0x49,
  Home: 0x4a,
  PageUp: 0x4b,
  Delete: 0x4c,
  End: 0x4d,
  PageDown: 0x4e,
  ArrowRight: 0x4f,
  ArrowLeft: 0x50,
  ArrowDown: 0x51,
  ArrowUp: 0x52,
  NumLock: 0x53,
  NumpadDivide: 0x54,
  NumpadMultiply: 0x55,
  NumpadSubtract: 0x56,
  NumpadAdd: 0x57,
  NumpadEnter: 0x58,
  NumpadDecimal: 0x63,
  ContextMenu: 0x65,
  IntlBackslash: 0x64,
  IntlRo: 0x87,
  IntlYen: 0x89,
  ControlLeft: 0xe0,
  ShiftLeft: 0xe1,
  AltLeft: 0xe2,
  MetaLeft: 0xe3,
  ControlRight: 0xe4,
  ShiftRight: 0xe5,
  AltRight: 0xe6,
  MetaRight: 0xe7,
};

export function hid(key) {
  let usage = usages[key];
  if (/^Key[A-Z]$/u.test(key)) usage = 4 + key.charCodeAt(3) - 65;
  if (/^Digit[0-9]$/u.test(key)) usage = 0x1e + ((Number(key[5]) + 9) % 10);
  if (/^Numpad[0-9]$/u.test(key)) usage = 0x59 + ((Number(key[6]) + 9) % 10);
  if (/^F(?:[1-9]|1[0-9]|2[0-4])$/u.test(key)) {
    const number = Number(key.slice(1));
    usage = number <= 12 ? 0x39 + number : 0x68 + number - 13;
  }
  return usage === undefined ? undefined : 0x70000 + usage;
}

export const buttons = [1, 3, 2, 4, 5];

// PointerEvent.buttons uses bit order left, right, middle, back, forward.
// A chord can change on pointermove, with no extra pointerdown or pointerup.
export function buttonChanges(previous, current) {
  const changes = [];
  for (const code of buttons) {
    const mask = 1 << (code - 1);
    if ((previous ^ current) & mask) {
      changes.push({ code, down: Boolean(current & mask) });
    }
  }
  return changes;
}
