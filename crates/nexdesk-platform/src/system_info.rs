use std::sync::OnceLock;

use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, Default, Serialize, Deserialize, Eq, PartialEq)]
#[serde(default)]
pub struct SystemInfo {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cpu: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub gpu: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub memory_bytes: Option<u64>,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub os: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub version: String,
}

pub const fn system_name() -> &'static str {
    platform::OS
}

pub fn host_name() -> Option<&'static str> {
    static NAME: OnceLock<Option<String>> = OnceLock::new();
    NAME.get_or_init(|| computer_name().as_deref().and_then(normalize_host_name))
        .as_deref()
}

fn normalize_host_name(raw: &str) -> Option<String> {
    let clean: String = raw.chars().filter(|c| !c.is_control()).collect();
    let clean = clean.trim();
    #[cfg(unix)]
    let clean = clean
        .strip_suffix(".local")
        .filter(|s| !s.is_empty())
        .unwrap_or(clean)
        .trim();
    let mut short: String = clean.chars().take(64).collect();
    short.truncate(short.trim_end().len());
    (!short.is_empty()).then_some(short)
}

#[cfg(target_os = "windows")]
#[allow(unsafe_code)]
fn computer_name() -> Option<String> {
    use windows_sys::Win32::System::SystemInformation::{
        ComputerNameDnsHostname, GetComputerNameExW,
    };

    let mut buf = [0u16; 256];
    let mut len = buf.len() as u32;
    // SAFETY: len is the number of writable UTF-16 units in buf. On success
    // the API returns the length excluding the terminating NUL.
    if unsafe { GetComputerNameExW(ComputerNameDnsHostname, buf.as_mut_ptr(), &mut len) } != 0
        && let Some(units) = buf.get(..len as usize)
        && let Ok(name) = String::from_utf16(units)
        && !name.trim().is_empty()
    {
        return Some(name);
    }
    std::env::var("COMPUTERNAME").ok()
}

#[cfg(unix)]
#[allow(unsafe_code)]
fn computer_name() -> Option<String> {
    let mut buf = [0u8; 256];
    // SAFETY: buf remains writable for the full size passed to gethostname.
    if unsafe { libc::gethostname(buf.as_mut_ptr().cast(), buf.len()) } != 0 {
        return None;
    }
    let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
    std::str::from_utf8(&buf[..end]).ok().map(str::to_owned)
}

pub fn system_info() -> &'static SystemInfo {
    static INFO: OnceLock<SystemInfo> = OnceLock::new();
    INFO.get_or_init(|| SystemInfo {
        host_name: host_name().map(str::to_owned),
        cpu: platform::cpu(),
        gpu: platform::gpu(),
        memory_bytes: platform::memory(),
        os: system_name().into(),
        version: option_env!("NEXDESK_VERSION")
            .filter(|v| !v.trim().is_empty())
            .unwrap_or(env!("CARGO_PKG_VERSION"))
            .into(),
    })
}

fn name(text: &str) -> Option<String> {
    let text = text.trim();
    (!text.is_empty()).then(|| text.to_owned())
}

#[cfg(target_os = "windows")]
#[allow(unsafe_code)]
mod platform {
    use std::{
        ffi::c_void,
        mem::{size_of, size_of_val},
        ptr::null_mut,
        slice,
    };

    use windows_sys::Win32::{
        Foundation::ERROR_SUCCESS,
        System::{
            Registry::{HKEY_LOCAL_MACHINE, RRF_RT_REG_SZ, RegGetValueW},
            SystemInformation::{GlobalMemoryStatusEx, MEMORYSTATUSEX},
        },
    };

    pub(super) const OS: &str = "Windows";

    pub(super) fn cpu() -> Option<String> {
        let wide = |text: &str| text.encode_utf16().chain([0]).collect::<Vec<_>>();
        let key = wide(r"HARDWARE\DESCRIPTION\System\CentralProcessor\0");
        let value = wide("ProcessorNameString");
        let mut text = [0u16; 256];
        let mut bytes = size_of_val(&text) as u32;
        // SAFETY: Both registry strings are NUL terminated. The initialized text
        // buffer is writable for the byte capacity supplied to RegGetValueW.
        let status = unsafe {
            RegGetValueW(
                HKEY_LOCAL_MACHINE,
                key.as_ptr(),
                value.as_ptr(),
                RRF_RT_REG_SZ,
                null_mut(),
                text.as_mut_ptr().cast(),
                &mut bytes,
            )
        };
        if status != ERROR_SUCCESS {
            return None;
        }
        let text = &text[..text.iter().position(|unit| *unit == 0)?];
        super::name(&String::from_utf16_lossy(text))
    }

    unsafe extern "C" {
        fn nexdesk_dxgi_gpu_names(
            visit: unsafe extern "C" fn(*mut c_void, *const u16, usize),
            context: *mut c_void,
        );
    }

    pub(super) fn gpu() -> Option<String> {
        unsafe extern "C" fn visit(context: *mut c_void, text: *const u16, length: usize) {
            // SAFETY: The synchronous DXGI bridge borrows the vector and provides
            // its initialized UTF-16 adapter description for this callback only.
            let (names, text) = unsafe {
                (
                    &mut *context.cast::<Vec<String>>(),
                    slice::from_raw_parts(text, length),
                )
            };
            if let Some(name) = super::name(&String::from_utf16_lossy(text))
                && !names.contains(&name)
            {
                names.push(name);
            }
        }
        let mut names = Vec::<String>::new();
        // SAFETY: The stack vector is live and exclusively borrowed until
        // enumeration returns. The native bridge never retains the callback.
        unsafe { nexdesk_dxgi_gpu_names(visit, (&mut names as *mut Vec<String>).cast()) };
        (!names.is_empty()).then(|| names.join(", "))
    }

    pub(super) fn memory() -> Option<u64> {
        let mut status = MEMORYSTATUSEX {
            dwLength: size_of::<MEMORYSTATUSEX>() as u32,
            ..Default::default()
        };
        // SAFETY: The writable structure has the size required by Win32.
        let result = unsafe { GlobalMemoryStatusEx(&mut status) };
        (result != 0 && status.ullTotalPhys > 0).then_some(status.ullTotalPhys)
    }
}

#[cfg(target_os = "macos")]
#[allow(unsafe_code)]
mod platform {
    use std::{
        ffi::{CStr, c_char},
        mem::size_of_val,
        ptr::null_mut,
    };

    pub(super) const OS: &str = "macOS";

    pub(super) fn cpu() -> Option<String> {
        let mut text = [0u8; 1024];
        let mut len = text.len();
        // SAFETY: The key is NUL terminated and len is the writable buffer's capacity.
        let result = unsafe {
            libc::sysctlbyname(
                c"machdep.cpu.brand_string".as_ptr(),
                text.as_mut_ptr().cast(),
                &mut len,
                null_mut(),
                0,
            )
        };
        if result != 0 {
            return None;
        }
        super::name(
            CStr::from_bytes_until_nul(text.get(..len)?)
                .ok()?
                .to_str()
                .ok()?,
        )
    }

    unsafe extern "C" {
        fn nexdesk_metal_gpu_name(text: *mut c_char, capacity: usize) -> bool;
    }

    pub(super) fn gpu() -> Option<String> {
        let mut text = [0u8; 1024];
        // SAFETY: The Metal bridge copies the name into this writable buffer
        // synchronously and releases its Objective-C objects before returning.
        if !unsafe { nexdesk_metal_gpu_name(text.as_mut_ptr().cast(), text.len()) } {
            return None;
        }
        super::name(CStr::from_bytes_until_nul(&text).ok()?.to_str().ok()?)
    }

    pub(super) fn memory() -> Option<u64> {
        let mut bytes = 0u64;
        let mut len = size_of_val(&bytes);
        // SAFETY: hw.memsize returns a uint64_t. The output and its length are
        // valid until the call returns, with no replacement value supplied.
        let result = unsafe {
            libc::sysctlbyname(
                c"hw.memsize".as_ptr(),
                (&mut bytes as *mut u64).cast(),
                &mut len,
                null_mut(),
                0,
            )
        };
        (result == 0 && len == size_of_val(&bytes) && bytes > 0).then_some(bytes)
    }
}

#[cfg(target_os = "linux")]
mod platform {
    pub(super) const OS: &str = "Linux";

    pub(super) fn cpu() -> Option<String> {
        let contents = std::fs::read_to_string("/proc/cpuinfo").ok()?;
        super::name(field(&contents, "model name")?)
    }

    pub(super) fn gpu() -> Option<String> {
        None
    }

    pub(super) fn memory() -> Option<u64> {
        let contents = std::fs::read_to_string("/proc/meminfo").ok()?;
        let mut fields = field(&contents, "MemTotal")?.split_whitespace();
        let kib = fields.next()?.parse::<u64>().ok()?;
        (fields.next()? == "kB" && kib > 0)
            .then(|| kib.checked_mul(1024))
            .flatten()
    }

    fn field<'a>(contents: &'a str, key: &str) -> Option<&'a str> {
        contents.lines().find_map(|line| {
            let (label, value) = line.split_once(':')?;
            (label.trim() == key).then_some(value.trim())
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn system_info_is_cached_and_reports_its_platform_and_version() {
        let info = system_info();
        assert!(std::ptr::eq(info, system_info()));
        assert_eq!(info.os, platform::OS);
        let expected_version = match option_env!("NEXDESK_VERSION") {
            Some(version) if !version.trim().is_empty() => version,
            _ => env!("CARGO_PKG_VERSION"),
        };
        assert_eq!(info.version, expected_version);
        assert!(info.memory_bytes.is_some_and(|bytes| bytes > 0));
    }

    #[test]
    fn computer_name_is_present_and_safe_for_display() {
        let name = host_name().expect("local computer name");
        assert!(!name.is_empty() && name.trim() == name);
        assert!(!name.chars().any(char::is_control));
        assert!(name.chars().count() <= 64);
        assert_eq!(system_info().host_name.as_deref(), Some(name));
    }

    #[test]
    fn computer_name_trims_whitespace_exposed_by_the_character_limit() {
        let prefix = "机".repeat(63);
        assert_eq!(normalize_host_name(&format!("{prefix} 后缀")), Some(prefix));
        assert_eq!(normalize_host_name(&"机".repeat(65)), Some("机".repeat(64)));
        assert_eq!(normalize_host_name(" \t\r\n "), None);
    }

    #[test]
    fn omitted_hardware_fields_stay_optional() {
        let info = serde_json::from_str::<SystemInfo>(r#"{"os":"Linux"}"#).unwrap();
        assert_eq!(info.os, "Linux");
        assert_eq!(info.host_name, None);
        assert_eq!(info.cpu, None);
        assert_eq!(
            serde_json::to_value(info).unwrap(),
            serde_json::json!({"os":"Linux"})
        );
    }
}
