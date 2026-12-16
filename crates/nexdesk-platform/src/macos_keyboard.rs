use crate::InputError;

const CAPS_LOCK: u32 = 0x0007_0039;
const ALPHA_SHIFT: u64 = 1 << 16; // kCGEventFlagMaskAlphaShift

/// One virtual keyboard per authorized input session, independent of the host's
/// physical keyboard, LEDs and other sessions.
#[derive(Clone, Copy, Default)]
pub(super) struct Keyboard {
    held: u8,
    caps_down: bool,
    caps_locked: bool,
}

impl Keyboard {
    /// Return the Quartz key code, or None for a state-only transition.
    pub(super) fn key(&mut self, usage: u32, down: bool) -> Result<Option<u16>, InputError> {
        if usage == CAPS_LOCK {
            // macOS can interpret key code 57 as a language switch. The viewer
            // sends that shortcut separately. Represent the lock only through
            // AlphaShift on subsequent events, never through a second switch.
            if down && !self.caps_down {
                self.caps_locked = !self.caps_locked;
            }
            self.caps_down = down;
            return Ok(None);
        }

        let code = key_code(usage).ok_or(InputError::Unsupported)?;
        if (0x0007_00e0..=0x0007_00e7).contains(&usage) {
            let bit = 1 << (usage - 0x0007_00e0);
            if down {
                self.held |= bit;
            } else {
                self.held &= !bit;
            }
        }
        Ok(Some(code))
    }

    pub(super) fn flags(self) -> u64 {
        let mut flags = if self.caps_locked { ALPHA_SHIFT } else { 0 };
        // A pair of left/right HID modifiers shares one Quartz flag.
        for (index, mask) in [1u64 << 18, 1u64 << 17, 1u64 << 19, 1u64 << 20]
            .into_iter()
            .enumerate()
        {
            if self.held & (0x11 << index) != 0 {
                flags |= mask;
            }
        }
        flags
    }
}

fn key_code(usage: u32) -> Option<u16> {
    if usage >> 16 != 7 {
        return None;
    }
    let id = (usage & 0xffff) as usize;
    Some(match id {
        4..=29 => [
            0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7,
            16, 6,
        ][id - 4],
        30..=39 => [18, 19, 20, 21, 23, 22, 26, 28, 25, 29][id - 30],
        40..=56 => [
            36, 53, 51, 48, 49, 27, 24, 33, 30, 42, 10, 41, 39, 50, 43, 47, 44,
        ][id - 40],
        58..=69 => [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111][id - 58],
        73 => 114,
        74 => 115,
        75 => 116,
        76 => 117,
        77 => 119,
        78 => 121,
        79 => 124,
        80 => 123,
        81 => 125,
        82 => 126,
        83 => 71,
        84..=99 => [
            75, 67, 78, 69, 76, 83, 84, 85, 86, 87, 88, 89, 91, 92, 82, 65,
        ][id - 84],
        224..=231 => [59, 56, 58, 55, 62, 60, 61, 54][id - 224],
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Injector, Input, InputLease};

    const KEY_A: u32 = 0x0007_0004;
    const LEFT_SHIFT: u32 = 0x0007_00e1;
    const RIGHT_SHIFT: u32 = 0x0007_00e5;

    #[test]
    fn caps_is_per_session_and_toggles_once_per_press() -> Result<(), InputError> {
        let mut keyboard = Keyboard::default();
        assert_eq!(keyboard.key(CAPS_LOCK, false)?, None);
        assert_eq!(keyboard.flags(), 0);
        for locked in [true, false] {
            let flags = if locked { 1 << 16 } else { 0 };
            for down in [true, true, true, false, false] {
                assert_eq!(keyboard.key(CAPS_LOCK, down)?, None);
                assert_eq!(keyboard.flags(), flags);
            }
            for down in [true, false] {
                assert_eq!(keyboard.key(KEY_A, down)?, Some(0));
                assert_eq!(keyboard.flags(), flags);
            }
            assert_eq!(Keyboard::default().flags(), 0);
        }
        Ok(())
    }

    #[test]
    fn both_sides_of_modifiers_remain_independent_of_caps_lock() -> Result<(), InputError> {
        let mut keyboard = Keyboard::default();
        for (offset, mask) in [(0, 1 << 18), (1, 1 << 17), (2, 1 << 19), (3, 1 << 20)] {
            let left = 0x0007_00e0 + offset;
            let right = left + 4;
            keyboard.key(left, true)?;
            assert_eq!(keyboard.flags(), mask);
            keyboard.key(CAPS_LOCK, true)?;
            keyboard.key(CAPS_LOCK, false)?;
            keyboard.key(right, true)?;
            keyboard.key(left, false)?;
            assert_eq!(keyboard.flags(), ALPHA_SHIFT | mask);
            keyboard.key(right, false)?;
            assert_eq!(keyboard.flags(), ALPHA_SHIFT);
            keyboard.key(CAPS_LOCK, true)?;
            keyboard.key(CAPS_LOCK, false)?;
            assert_eq!(keyboard.flags(), 0);
        }
        assert_eq!(keyboard.key(LEFT_SHIFT, true)?, Some(56));
        assert_eq!(keyboard.key(RIGHT_SHIFT, true)?, Some(60));
        assert_eq!(keyboard.key(KEY_A, true)?, Some(0));
        assert_eq!(keyboard.flags(), 1 << 17);
        Ok(())
    }

    impl Injector for Keyboard {
        fn send(&mut self, input: Input) -> Result<(), InputError> {
            if let Input::Key { usage, down } = input {
                self.key(usage, down)?;
            }
            Ok(())
        }
    }

    #[test]
    fn releasing_a_lease_clears_held_keys_but_keeps_the_lock() -> Result<(), InputError> {
        let mut lease = InputLease::new(Keyboard::default());
        let press = |usage| Input::Key { usage, down: true };
        lease.send(press(LEFT_SHIFT))?;
        lease.send(press(CAPS_LOCK))?;
        lease.send(press(CAPS_LOCK))?;
        lease.release();
        assert_eq!(lease.backend.flags(), ALPHA_SHIFT);
        lease.send(press(CAPS_LOCK))?;
        assert_eq!(lease.backend.flags(), 0);
        Ok(())
    }
}
