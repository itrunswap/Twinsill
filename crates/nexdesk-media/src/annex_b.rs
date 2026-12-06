//! Split a single Annex-B access unit before passing it to CoreMedia. The C
//! bridge copies just the compressed NALs into the length-prefixed sample.

pub(crate) const MAX_ACCESS_UNIT: usize = 16 * 1024 * 1024;
const MAX_NALS: usize = 4096;
const MAX_SETS_PER_TYPE: usize = 16;
const MAX_SET_BYTES: usize = 64 * 1024;

#[derive(Clone, Copy, Debug)]
#[repr(u32)]
pub(crate) enum Format {
    H264 = 1,
    Hevc = 2,
}

impl Format {
    fn nal_type(self, nal: &[u8]) -> Option<u8> {
        let &header = nal.first()?;
        if header & 0x80 != 0 {
            return None;
        }
        match self {
            Self::H264 => (header & 31 != 0).then_some(header & 31),
            Self::Hevc => (nal.get(1)? & 7 != 0).then_some((header >> 1) & 63),
        }
    }

    fn parameter(self, kind: u8) -> Option<usize> {
        match (self, kind) {
            (Self::Hevc, 32) => Some(0),
            (Self::H264, 7) | (Self::Hevc, 33) => Some(1),
            (Self::H264, 8) | (Self::Hevc, 34) => Some(2),
            _ => None,
        }
    }
}

pub(crate) struct AccessUnit<'a> {
    pub nals: Vec<&'a [u8]>,
    pub parameters: [Vec<&'a [u8]>; 3],
    pub picture: bool,
    pub random_access: bool,
}

impl<'a> AccessUnit<'a> {
    pub(crate) fn parse(format: Format, bytes: &'a [u8]) -> Option<Self> {
        fn start(bytes: &[u8]) -> Option<usize> {
            bytes.windows(3).position(|prefix| prefix == [0, 0, 1])
        }

        if !(1..=MAX_ACCESS_UNIT).contains(&bytes.len()) {
            return None;
        }
        let first = start(bytes)?;
        if bytes[..first].iter().any(|&byte| byte != 0) {
            return None;
        }

        let mut result = Self {
            nals: Vec::new(),
            parameters: Default::default(),
            picture: false,
            random_access: false,
        };
        let mut remaining = &bytes[first + 3..];
        let mut prefixed_bytes = 0;
        for _ in 0..MAX_NALS {
            let next = start(remaining);
            let unit = &remaining[..next.unwrap_or(remaining.len())];
            let end = unit.iter().rposition(|&byte| byte != 0)? + 1;
            let nal = &unit[..end];
            let kind = format.nal_type(nal)?;
            if let Some(index) = format.parameter(kind) {
                let sets = &mut result.parameters[index];
                if sets.len() >= MAX_SETS_PER_TYPE || nal.len() > MAX_SET_BYTES {
                    return None;
                }
                sets.push(nal);
            } else {
                prefixed_bytes += 4 + nal.len();
                if prefixed_bytes > MAX_ACCESS_UNIT {
                    return None;
                }
                result.nals.push(nal);
                let (picture, key) = match format {
                    Format::H264 => ((1..=5).contains(&kind), kind == 5),
                    Format::Hevc => (kind <= 31, (16..=21).contains(&kind)),
                };
                result.picture |= picture;
                result.random_access |= key;
            }
            match next {
                Some(offset) => remaining = &remaining[offset + 3..],
                None => return Some(result),
            }
        }
        None
    }
}

#[derive(Default)]
pub(crate) struct ParameterSets([Vec<Vec<u8>>; 3]);

impl ParameterSets {
    /// Windows encoders send their current parameter sets before a keyframe.
    /// Keep sets of each kind across access units and replace a kind when it
    /// is sent again, including several sets of that kind in the same unit.
    pub(crate) fn update(&mut self, incoming: [Vec<&[u8]>; 3]) -> bool {
        let mut changed = false;
        for (saved, received) in self.0.iter_mut().zip(incoming) {
            if !received.is_empty() && !saved.iter().map(Vec::as_slice).eq(received.iter().copied())
            {
                *saved = received.into_iter().map(<[u8]>::to_vec).collect();
                changed = true;
            }
        }
        changed
    }

    pub(crate) fn complete(&self, format: Format) -> bool {
        let first = usize::from(matches!(format, Format::H264));
        self.0[first..].iter().all(|sets| !sets.is_empty())
    }

    pub(crate) fn iter(&self) -> impl Iterator<Item = &[u8]> {
        self.0.iter().flatten().map(Vec::as_slice)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn h264_mixed_start_codes_split_at_parameter_sets_and_preserve_escaped_data() {
        let data = [
            0, 0, 0, 1, 0x67, 0x64, 0, 0, 1, 0x68, 0xab, 0, 0, 0, 1, 0x65, 0, 0, 3, 1, 0, 0,
        ];
        let unit = AccessUnit::parse(Format::H264, &data).unwrap();
        assert_eq!(unit.nals, [&[0x65, 0, 0, 3, 1][..]]);
        assert!(unit.picture && unit.random_access);

        let mut cache = ParameterSets::default();
        assert!(cache.update(unit.parameters.clone()));
        assert!(!cache.update(unit.parameters));
        assert!(cache.complete(Format::H264));
        assert_eq!(
            cache.iter().collect::<Vec<_>>(),
            [&[0x67, 0x64][..], &[0x68, 0xab][..]]
        );
        let replacement = AccessUnit::parse(Format::H264, &[0, 0, 1, 0x67, 0x4d]).unwrap();
        assert!(!replacement.picture);
        assert!(cache.update(replacement.parameters));
        assert_eq!(
            cache.iter().collect::<Vec<_>>(),
            [&[0x67, 0x4d][..], &[0x68, 0xab][..]]
        );
    }

    #[test]
    fn hevc_requires_three_parameter_kinds_and_recognizes_irap_and_delta_pictures() {
        let first =
            AccessUnit::parse(Format::Hevc, &[0, 0, 1, 64, 1, 7, 0, 0, 1, 66, 1, 8]).unwrap();
        let mut cache = ParameterSets::default();
        assert!(cache.update(first.parameters));
        assert!(!cache.complete(Format::Hevc));

        let next =
            AccessUnit::parse(Format::Hevc, &[0, 0, 1, 68, 1, 9, 0, 0, 1, 42, 1, 3]).unwrap();
        assert!(next.picture && next.random_access);
        assert!(cache.update(next.parameters));
        assert!(cache.complete(Format::Hevc));
        assert_eq!(
            cache.iter().collect::<Vec<_>>(),
            [&[64, 1, 7][..], &[66, 1, 8][..], &[68, 1, 9][..]]
        );
        let delta = AccessUnit::parse(Format::Hevc, &[0, 0, 1, 2, 1, 3]).unwrap();
        assert!(delta.picture && !delta.random_access);
        assert!(!cache.update(delta.parameters));
    }

    #[test]
    fn windows_encoder_fixtures_supply_a_complete_random_access_picture() {
        for (format, bytes) in [
            (
                Format::H264,
                &include_bytes!("../fixtures/windows-openh264-sdr-1080p.h264")[..],
            ),
            (
                Format::Hevc,
                &include_bytes!("../fixtures/windows-mf-bt709-full-320x184.hevc")[..],
            ),
        ] {
            let unit = AccessUnit::parse(format, bytes).unwrap();
            assert!(unit.picture && unit.random_access);
            let mut cache = ParameterSets::default();
            assert!(cache.update(unit.parameters));
            assert!(cache.complete(format));
        }
    }

    #[test]
    fn malformed_or_excessive_access_units_are_rejected() {
        for bad in [
            &[][..],
            &[0, 0, 1][..],
            &[1, 0, 0, 1, 5][..],
            &[0, 0, 1, 0x85][..],
            &[0, 0, 1, 0, 0, 1, 5][..],
        ] {
            assert!(AccessUnit::parse(Format::H264, bad).is_none());
        }
        assert!(AccessUnit::parse(Format::Hevc, &[0, 0, 1, 38, 8]).is_none());
        assert!(AccessUnit::parse(Format::H264, &vec![0; MAX_ACCESS_UNIT + 1]).is_none());
        assert!(AccessUnit::parse(Format::H264, &[0, 0, 1, 1].repeat(MAX_NALS + 1)).is_none());
    }
}
