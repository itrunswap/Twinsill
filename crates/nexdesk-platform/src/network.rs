//! Broadcast discovery on private and shared IPv4 subnets. Point-to-point
//! and /32 interfaces remain available for explicit direct connections.

use std::{io, net::Ipv4Addr};

use nexdesk_core::{MacAddress, local_ipv4};
use std::net::UdpSocket;

#[cfg(windows)]
#[path = "network_windows.rs"]
#[allow(unsafe_code)]
mod adapter;
#[cfg(unix)]
#[path = "network_unix.rs"]
#[allow(unsafe_code)]
mod adapter;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct PrivateSubnet {
    address: Ipv4Addr,
    mask: u32,
}

impl PrivateSubnet {
    pub fn new(address: Ipv4Addr, prefix: u8) -> Option<Self> {
        if !local_ipv4(address) || !(1..=30).contains(&prefix) {
            return None;
        }
        let subnet = Self {
            address,
            mask: u32::MAX << (32 - prefix),
        };
        (local_ipv4(Ipv4Addr::from(u32::from(address) & subnet.mask))
            && local_ipv4(subnet.broadcast())
            && subnet.contains(address))
        .then_some(subnet)
    }

    pub fn address(self) -> Ipv4Addr {
        self.address
    }

    pub fn broadcast(self) -> Ipv4Addr {
        Ipv4Addr::from(u32::from(self.address) | !self.mask)
    }

    pub fn contains(self, source: Ipv4Addr) -> bool {
        let local = u32::from(self.address);
        let peer = u32::from(source);
        let network = local & self.mask;
        local_ipv4(source)
            && peer & self.mask == network
            && peer != network
            && peer != u32::from(self.broadcast())
    }
}

/// Read the current prefixes from the OS instead of assuming that LANs use a /24.
pub fn private_ipv4_subnets() -> io::Result<Vec<PrivateSubnet>> {
    let (mut subnets, _) = adapter::enumerate()?;
    subnets.sort_by_key(|subnet| (subnet.address, subnet.mask));
    subnets.dedup();
    Ok(subnets)
}

/// Only advertise addresses associated with active local IPv4 networks.
pub fn primary_mac_addresses() -> Vec<MacAddress> {
    adapter::enumerate()
        .map(|(_, macs)| macs)
        .unwrap_or_default()
}

pub fn send_wol(mac: MacAddress, broadcast: Option<Ipv4Addr>) -> io::Result<()> {
    let packet = mac.magic_packet();
    send_on(&private_ipv4_subnets()?, broadcast, |subnet| {
        let socket = UdpSocket::bind((subnet.address(), 0))?;
        socket.set_broadcast(true)?;
        socket.send_to(&packet, (subnet.broadcast(), 9))?;
        Ok(())
    })
}

fn send_on(
    subnets: &[PrivateSubnet],
    broadcast: Option<Ipv4Addr>,
    mut send: impl FnMut(PrivateSubnet) -> io::Result<()>,
) -> io::Result<()> {
    let mut result = Err(io::Error::new(
        io::ErrorKind::AddrNotAvailable,
        "no matching private LAN broadcast",
    ));
    for &subnet in subnets {
        if broadcast.is_none_or(|b| b == subnet.broadcast()) {
            let attempt = send(subnet);
            if result.is_err() {
                result = attempt;
            }
        }
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wake_is_restricted_to_directed_local_broadcasts() {
        let subnet = PrivateSubnet::new(Ipv4Addr::new(192, 168, 1, 10), 24).unwrap();
        for ip in [
            "8.8.8.8",
            "255.255.255.255",
            "192.168.1.10",
            "192.168.2.255",
        ] {
            assert!(send_on(&[subnet], Some(ip.parse().unwrap()), |_| panic!()).is_err());
        }
        for dest in [None, Some(subnet.broadcast())] {
            assert!(send_on(&[subnet], dest, |_| Ok(())).is_ok());
        }
    }

    #[test]
    fn shared_subnets_keep_their_real_broadcast_boundary() {
        let ip = Ipv4Addr::new(100, 64, 12, 1);
        let network = PrivateSubnet::new(ip, 24).unwrap();
        assert!(network.contains(Ipv4Addr::new(100, 64, 12, 2)));
        assert!(!network.contains(Ipv4Addr::new(100, 64, 13, 2)));
        assert!(PrivateSubnet::new(ip, 9).is_none());
        assert!(PrivateSubnet::new(ip, 32).is_none());
    }

    #[test]
    fn requires_private_unicast_in_the_actual_subnet() {
        let subnet = PrivateSubnet::new(Ipv4Addr::new(192, 168, 5, 12), 23).unwrap();
        assert_eq!(subnet.broadcast(), Ipv4Addr::new(192, 168, 5, 255));
        assert!(subnet.contains(Ipv4Addr::new(192, 168, 4, 10)));
        for address in [
            Ipv4Addr::new(192, 168, 6, 10),
            Ipv4Addr::new(192, 168, 5, 255),
            Ipv4Addr::new(192, 168, 4, 0),
            Ipv4Addr::LOCALHOST,
        ] {
            assert!(!subnet.contains(address));
        }
        assert!(PrivateSubnet::new(Ipv4Addr::new(8, 8, 4, 4), 24).is_none());
        assert!(PrivateSubnet::new(Ipv4Addr::new(10, 0, 0, 1), 32).is_none());
        assert!(PrivateSubnet::new(Ipv4Addr::new(192, 168, 2, 2), 8).is_none());
    }
}
