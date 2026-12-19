use std::{io, net::Ipv4Addr, ptr};

use super::{MacAddress, PrivateSubnet};

struct Interfaces(*mut libc::ifaddrs);

impl Drop for Interfaces {
    fn drop(&mut self) {
        if !self.0.is_null() {
            // SAFETY: getifaddrs allocated this list and it has a single owner.
            unsafe { libc::freeifaddrs(self.0) };
        }
    }
}

pub(super) fn enumerate() -> io::Result<(Vec<PrivateSubnet>, Vec<MacAddress>)> {
    let mut list = ptr::null_mut();
    // SAFETY: getifaddrs receives writable storage for one result pointer.
    if unsafe { libc::getifaddrs(&mut list) } != 0 {
        return Err(io::Error::last_os_error());
    }
    let owner = Interfaces(list);
    let mut current = owner.0;
    let mut result = Vec::new();
    let mut macs = Vec::new();
    let mut names = Vec::new();
    let mut links = Vec::new();
    // SAFETY: All nodes and their sockaddr data are owned by the live OS list.
    while let Some(interface) = unsafe { current.as_ref() } {
        current = interface.ifa_next;
        let required = (libc::IFF_UP | libc::IFF_BROADCAST) as libc::c_uint;
        if interface.ifa_flags & required != required
            || interface.ifa_flags & libc::IFF_LOOPBACK as libc::c_uint != 0
            || interface.ifa_name.is_null()
        {
            continue;
        }
        // SAFETY: The list owns the NUL-terminated name until owner drops.
        let name = unsafe { std::ffi::CStr::from_ptr(interface.ifa_name) };
        if let Some(mac) = link_address(interface.ifa_addr) {
            links.push((name, mac));
        }
        if let (Some(ip), Some(mask)) = (ipv4(interface.ifa_addr), ipv4(interface.ifa_netmask)) {
            let mask = u32::from(mask);
            let prefix = mask.leading_ones();
            if mask.count_ones() == prefix
                && let Some(subnet) = PrivateSubnet::new(ip, prefix as u8)
            {
                names.push(name);
                result.push(subnet);
            }
        }
    }
    for (name, mac) in links {
        if names.contains(&name) && !macs.contains(&mac) {
            macs.push(mac);
        }
    }
    Ok((result, macs))
}

fn ipv4(address: *const libc::sockaddr) -> Option<Ipv4Addr> {
    // SAFETY: The caller passes getifaddrs records while their list is live.
    let family = unsafe { address.as_ref()?.sa_family };
    if i32::from(family) != libc::AF_INET {
        return None;
    }
    // SAFETY: An AF_INET sockaddr from getifaddrs contains sockaddr_in.
    let raw = unsafe { (*address.cast::<libc::sockaddr_in>()).sin_addr.s_addr };
    Some(Ipv4Addr::from(raw.to_ne_bytes()))
}

fn link_address(address: *const libc::sockaddr) -> Option<MacAddress> {
    if address.is_null() {
        return None;
    }
    #[cfg(any(target_os = "linux", target_os = "android"))]
    // SAFETY: An AF_PACKET record in the live getifaddrs list is a sockaddr_ll.
    unsafe {
        if i32::from((*address).sa_family) == libc::AF_PACKET {
            let link = &*address.cast::<libc::sockaddr_ll>();
            if link.sll_halen == 6 {
                return MacAddress::from_octets(link.sll_addr[..6].try_into().ok()?);
            }
        }
    }
    #[cfg(target_vendor = "apple")]
    // SAFETY: AF_LINK has a variable-length name before the MAC. Bound both
    // fields against sdl_len rather than assuming the nominal sdl_data size.
    unsafe {
        if i32::from((*address).sa_family) == libc::AF_LINK {
            let link = address.cast::<libc::sockaddr_dl>();
            let offset =
                std::mem::offset_of!(libc::sockaddr_dl, sdl_data) + usize::from((*link).sdl_nlen);
            if (*link).sdl_alen == 6 && offset + 6 <= usize::from((*link).sdl_len) {
                return MacAddress::from_octets(
                    *address.cast::<u8>().add(offset).cast::<[u8; 6]>(),
                );
            }
        }
    }
    None
}
