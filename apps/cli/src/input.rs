use std::collections::BTreeMap;

use crossterm::event::{
    KeyCode, KeyEvent, KeyEventKind, KeyModifiers, ModifierKeyCode, MouseButton, MouseEvent,
    MouseEventKind,
};
use nexdesk_session::control::{Action, ActionKind};

use crate::render::Layout;

pub(crate) const HID: u32 = 0x0007_0000;

pub(crate) fn usage(key: KeyCode) -> Option<(u32, bool)> {
    let (usage, shift) = match key {
        KeyCode::Char(c @ 'a'..='z') => (4 + (c as u32 - 'a' as u32), false),
        KeyCode::Char(c @ 'A'..='Z') => (4 + (c as u32 - 'A' as u32), true),
        KeyCode::Char(c @ '1'..='9') => (0x1e + (c as u32 - '1' as u32), false),
        KeyCode::Char('0') => (0x27, false),
        KeyCode::Enter => (0x28, false),
        KeyCode::Esc => (0x29, false),
        KeyCode::Backspace => (0x2a, false),
        KeyCode::Tab | KeyCode::BackTab => (0x2b, key == KeyCode::BackTab),
        KeyCode::Char(' ') => (0x2c, false),
        KeyCode::Char(c) => return punctuation(c),
        KeyCode::CapsLock => (0x39, false),
        KeyCode::F(n @ 1..=12) => (0x39 + u32::from(n), false),
        KeyCode::F(n @ 13..=24) => (0x68 + u32::from(n) - 13, false),
        KeyCode::Insert => (0x49, false),
        KeyCode::Home => (0x4a, false),
        KeyCode::PageUp => (0x4b, false),
        KeyCode::Delete => (0x4c, false),
        KeyCode::End => (0x4d, false),
        KeyCode::PageDown => (0x4e, false),
        KeyCode::Right => (0x4f, false),
        KeyCode::Left => (0x50, false),
        KeyCode::Down => (0x51, false),
        KeyCode::Up => (0x52, false),
        KeyCode::Modifier(modifier) => (
            match modifier {
                ModifierKeyCode::LeftControl => 0xe0,
                ModifierKeyCode::LeftShift => 0xe1,
                ModifierKeyCode::LeftAlt => 0xe2,
                ModifierKeyCode::LeftSuper => 0xe3,
                ModifierKeyCode::RightControl => 0xe4,
                ModifierKeyCode::RightShift => 0xe5,
                ModifierKeyCode::RightAlt => 0xe6,
                ModifierKeyCode::RightSuper => 0xe7,
                _ => return None,
            },
            false,
        ),
        _ => return None,
    };
    Some((HID + usage, shift))
}

fn punctuation(key: char) -> Option<(u32, bool)> {
    const SYMBOLS: [(char, char, u32); 21] = [
        ('-', '_', 0x2d),
        ('=', '+', 0x2e),
        ('[', '{', 0x2f),
        (']', '}', 0x30),
        ('\\', '|', 0x31),
        (';', ':', 0x33),
        ('\'', '"', 0x34),
        ('`', '~', 0x35),
        (',', '<', 0x36),
        ('.', '>', 0x37),
        ('/', '?', 0x38),
        ('1', '!', 0x1e),
        ('2', '@', 0x1f),
        ('3', '#', 0x20),
        ('4', '$', 0x21),
        ('5', '%', 0x22),
        ('6', '^', 0x23),
        ('7', '&', 0x24),
        ('8', '*', 0x25),
        ('9', '(', 0x26),
        ('0', ')', 0x27),
    ];
    SYMBOLS.iter().find_map(|&(plain, shifted, usage)| {
        (plain == key || shifted == key).then_some((HID + usage, shifted == key))
    })
}

pub(crate) fn modifiers(flags: KeyModifiers, shifted: bool) -> impl Iterator<Item = u32> {
    [
        (0xe0, flags.contains(KeyModifiers::CONTROL)),
        (0xe1, shifted || flags.contains(KeyModifiers::SHIFT)),
        (0xe2, flags.contains(KeyModifiers::ALT)),
        (
            0xe3,
            flags.intersects(KeyModifiers::SUPER | KeyModifiers::META),
        ),
    ]
    .into_iter()
    .filter_map(|(usage, active)| active.then_some(HID + usage))
}

pub(crate) fn shortcut(key: KeyEvent, letter: char) -> bool {
    key.modifiers.contains(KeyModifiers::CONTROL)
        && matches!(key.code, KeyCode::Char(c) if c.eq_ignore_ascii_case(&letter))
}

#[derive(Default)]
pub(crate) struct Keyboard {
    held: BTreeMap<u32, Vec<u32>>,
}

impl Keyboard {
    fn down(&self, code: u32) -> bool {
        self.held.contains_key(&code) || self.held.values().any(|mods| mods.contains(&code))
    }

    pub fn stroke(&mut self, key: KeyEvent, releases: bool) -> Vec<(u32, bool)> {
        let mut events = Vec::new();
        let Some((code, shifted)) = usage(key.code) else {
            return events;
        };
        if key.kind == KeyEventKind::Release {
            if let Some(mods) = self.held.remove(&code) {
                if !self.down(code) {
                    events.push((code, false));
                }
                for modifier in mods.into_iter().rev() {
                    if !self.down(modifier) {
                        events.push((modifier, false));
                    }
                }
            }
            return events;
        }
        if self.held.contains_key(&code) {
            return events;
        }
        // Enhanced keyboards can send physical modifier events; other terminals
        // report only flags. Share synthetic modifiers across overlapping keys.
        let mods: Vec<_> = modifiers(key.modifiers, shifted)
            .filter(|&m| {
                m != code
                    && m + 4 != code
                    && !self.held.contains_key(&m)
                    && !self.held.contains_key(&(m + 4))
            })
            .collect();
        for &m in &mods {
            if !self.down(m) {
                events.push((m, true));
            }
        }
        if !self.down(code) {
            events.push((code, true));
        }
        if releases {
            self.held.insert(code, mods);
        } else {
            events.push((code, false));
            events.extend(mods.into_iter().rev().map(|m| (m, false)));
        }
        events
    }
}

#[derive(Default)]
pub(crate) struct Mouse {
    buttons: u8,
}

impl Mouse {
    pub fn actions(&mut self, layout: Layout, event: MouseEvent, pixels: bool) -> Vec<Action> {
        use MouseEventKind::*;
        let button = |key| match key {
            MouseButton::Left => 1u32,
            MouseButton::Right => 2,
            MouseButton::Middle => 3,
        };
        let captured = match event.kind {
            Drag(key) | Up(key) if self.buttons & (1 << button(key)) != 0 => true,
            Drag(_) | Up(_) => return Vec::new(),
            _ => false,
        };
        let Some((x, y)) = layout.pointer(event.column, event.row, pixels, captured) else {
            return Vec::new();
        };
        let motion = Action {
            x,
            y,
            ..Action::simple(ActionKind::Move)
        };
        match event.kind {
            Moved | Drag(_) => vec![motion],
            Down(key) | Up(key) => {
                let code = button(key);
                let down = matches!(event.kind, Down(_));
                if down {
                    self.buttons |= 1 << code;
                } else {
                    self.buttons &= !(1 << code);
                }
                vec![Action {
                    x,
                    y,
                    code,
                    down,
                    ..Action::simple(ActionKind::Button)
                }]
            }
            kind => {
                let (x, y) = match kind {
                    ScrollUp => (0, 120),
                    ScrollDown => (0, -120),
                    ScrollLeft => (120, 0),
                    ScrollRight => (-120, 0),
                    _ => unreachable!(),
                };
                // Legacy control channels carry no pointer position on a wheel event.
                vec![
                    motion,
                    Action {
                        x,
                        y,
                        ..Action::simple(ActionKind::Wheel)
                    },
                ]
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shared_shortcut_modifiers_remain_down_until_the_last_release() {
        let mut keys = Keyboard::default();
        let press = |key| KeyEvent::new(KeyCode::Char(key), KeyModifiers::CONTROL);
        let release = |key| KeyEvent {
            kind: KeyEventKind::Release,
            ..press(key)
        };
        assert_eq!(
            keys.stroke(press('a'), true),
            [(HID + 0xe0, true), (HID + 4, true)]
        );
        assert_eq!(keys.stroke(press('b'), true), [(HID + 5, true)]);
        assert_eq!(keys.stroke(release('a'), true), [(HID + 4, false)]);
        assert_eq!(
            keys.stroke(release('b'), true),
            [(HID + 5, false), (HID + 0xe0, false)]
        );
        assert_eq!(
            keys.stroke(press('a'), false),
            [
                (HID + 0xe0, true),
                (HID + 4, true),
                (HID + 4, false),
                (HID + 0xe0, false)
            ]
        );
    }

    #[test]
    fn physical_right_shift_does_not_duplicate_left_shift() {
        let mut keys = Keyboard::default();
        let shift = KeyEvent::new(
            KeyCode::Modifier(ModifierKeyCode::RightShift),
            KeyModifiers::SHIFT,
        );
        assert_eq!(keys.stroke(shift, true), [(HID + 0xe5, true)]);
        assert_eq!(
            keys.stroke(KeyEvent::new(KeyCode::Char('!'), KeyModifiers::SHIFT), true),
            [(HID + 0x1e, true)]
        );
    }
}
