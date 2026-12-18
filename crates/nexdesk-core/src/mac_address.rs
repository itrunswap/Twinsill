use std::{fmt, str::FromStr};

/// A nonzero unicast EUI-48 address. Locally administered addresses are valid.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
pub struct MacAddress([u8; 6]);

impl MacAddress {
    pub fn from_octets(bytes: [u8; 6]) -> Option<Self> {
        (bytes != [0; 6] && bytes[0] & 1 == 0).then_some(Self(bytes))
    }

    pub fn magic_packet(&self) -> [u8; 102] {
        let mut packet = [0xff; 102];
        for chunk in packet[6..].chunks_exact_mut(6) {
            chunk.copy_from_slice(&self.0);
        }
        packet
    }
}

impl FromStr for MacAddress {
    type Err = &'static str;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        const INVALID: &str = "invalid unicast MAC address";
        if s.len() != 17 || !matches!(s.as_bytes()[2], b':' | b'-') {
            return Err(INVALID);
        }
        let mut octets = [0; 6];
        let mut parts = s.split(char::from(s.as_bytes()[2]));
        for octet in &mut octets {
            let part = parts.next().ok_or(INVALID)?;
            if part.len() != 2 || !part.bytes().all(|b| b.is_ascii_hexdigit()) {
                return Err(INVALID);
            }
            *octet = u8::from_str_radix(part, 16).map_err(|_| INVALID)?;
        }
        Self::from_octets(octets).ok_or(INVALID)
    }
}

impl fmt::Display for MacAddress {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let [a, b, c, d, e, g] = self.0;
        write!(f, "{a:02X}:{b:02X}:{c:02X}:{d:02X}:{e:02X}:{g:02X}")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unicast_address_and_magic_packet() {
        let mac = "aa-BB-cc-DD-ee-ff".parse::<MacAddress>().unwrap();
        assert_eq!(mac.to_string(), "AA:BB:CC:DD:EE:FF");
        assert_eq!(mac, mac.to_string().parse().unwrap());
        let packet = mac.magic_packet();
        assert_eq!(packet.len(), 102);
        assert_eq!(packet[..6], [255; 6]);
        assert_eq!(packet[6..], [170, 187, 204, 221, 238, 255].repeat(16));
        for bad in [
            "00:00:00:00:00:00",
            "01:02:03:04:05:06",
            "FF-FF-FF-FF-FF-FF",
            "aa:bb:cc:dd:ee",
            "aa-bb:cc:dd:ee:ff",
            "02:+0:00:00:00:01",
            "02:00:00:00:00:GG",
        ] {
            assert!(bad.parse::<MacAddress>().is_err());
        }
    }
}
