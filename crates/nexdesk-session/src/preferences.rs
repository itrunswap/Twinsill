//! Persisted desktop choices shared by the store and live sessions.

pub use nexdesk_media::{Codec, EncodingPreference, Quality, ResolutionLimit};
use serde::{Deserialize, Serialize};

/// Session-scoped file consent is deliberately separate from Capabilities:
/// neither a video connection nor an inbox can grant directory management.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
#[repr(u32)]
pub enum QuickFiles {
    #[default]
    Off = 0,
    Receive = 1,
    Both = 3,
}

impl QuickFiles {
    pub fn limited(self, maximum: Self) -> Self {
        match (self, maximum) {
            (Self::Off, _) | (_, Self::Off) => Self::Off,
            (Self::Both, Self::Both) => Self::Both,
            _ => Self::Receive,
        }
    }
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize)]
#[serde(transparent)]
pub struct Capabilities(u32);

impl<'de> Deserialize<'de> for Capabilities {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        Self::from_bits(u32::deserialize(deserializer)?)
            .ok_or_else(|| serde::de::Error::custom("unknown desktop capability"))
    }
}

impl Capabilities {
    pub const fn bits(self) -> u32 {
        self.0
    }

    pub const AUDIO: Self = Self(1);
    pub const CLIPBOARD: Self = Self(2);
    pub const FILE_READ: Self = Self(4);
    pub const FILE_WRITE: Self = Self(8);
    pub const DISPLAY: Self = Self(16);
    pub const TEXT: Self = Self(32);
    pub const SHELL: Self = Self(64);
    /// Standalone, append-only delivery. Never combine with desktop or manager grants.
    pub const FILE_DROP: Self = Self(128);
    pub const ALL: Self = Self(255);

    pub fn is_file_request(self) -> bool {
        self == Self::FILE_DROP
            || (self.any_files() && Self::FILE_READ.with(Self::FILE_WRITE).includes(self))
    }

    pub fn from_bits(value: u32) -> Option<Self> {
        (value & !Self::ALL.0 == 0).then_some(Self(value))
    }

    pub fn intersection(self, other: Self) -> Self {
        Self(self.0 & other.0)
    }
    pub fn without(self, other: Self) -> Self {
        Self(self.0 & !other.0)
    }
    pub fn with(self, other: Self) -> Self {
        Self(self.0 | other.0)
    }
    pub fn includes(self, other: Self) -> bool {
        self.intersection(other) == other
    }
    pub fn any_files(self) -> bool {
        self.0 & (Self::FILE_READ.0 | Self::FILE_WRITE.0 | Self::FILE_DROP.0) != 0
    }
}
