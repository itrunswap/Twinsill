//! Dart native ports accept messages from any thread and safely reject closed ports.
use nexdesk_core::CursorKind;
use std::ffi::{CStr, c_char, c_void};

pub(crate) type Post = extern "C" fn(i64, *mut c_void) -> bool;

// Dart Native API v2 Dart_CObject. The union has pointer/64-bit
// alignment; reserve its entire storage (including external-typed-data fields).
#[repr(C)]
union DartValue {
    integer: i32,
    string: *const c_char,
    storage: [u64; 5],
}
#[repr(C)]
struct DartObject {
    tag: i32,
    value: DartValue,
}

pub(crate) fn post_integer(port: i64, send: Post, value: i32) -> bool {
    let mut object = DartObject {
        tag: 2,
        value: DartValue { storage: [0; 5] },
    };
    object.value.integer = value;
    send(port, (&raw mut object).cast())
}

pub(crate) fn post_string(port: i64, send: Post, value: &CStr) -> bool {
    let mut object = DartObject {
        tag: 5, // Dart_CObject_kString, copied by the VM before it returns.
        value: DartValue { storage: [0; 5] },
    };
    object.value.string = value.as_ptr();
    send(port, (&raw mut object).cast())
}

#[derive(Default)]
pub(crate) struct CursorPorts(std::sync::Mutex<CursorState>);

#[derive(Default)]
struct CursorState {
    kind: CursorKind,
    ports: Vec<(i64, Post)>,
}

impl CursorPorts {
    pub(crate) fn update(&self, wire: Option<u32>) {
        let kind = CursorKind::from_wire(wire.unwrap_or_default());
        let ports = {
            let Ok(mut state) = self.0.lock() else { return };
            if kind == state.kind {
                return;
            }
            state.kind = kind;
            state.ports.clone()
        };
        for (port, send) in ports {
            if !post_integer(port, send, kind as i32) {
                self.subscribe(port, None);
            }
        }
    }

    fn subscribe(&self, port: i64, send: Option<Post>) -> bool {
        let Ok(mut state) = self.0.lock() else {
            return false;
        };
        state.ports.retain(|&(p, _)| p != port);
        let Some(send) = send else { return true };
        if state.ports.len() >= 8 {
            return false;
        }
        state.ports.push((port, send));
        let kind = state.kind;
        drop(state);
        if !post_integer(port, send, kind as i32) {
            self.subscribe(port, None);
            return false;
        }
        true
    }
}

/// # Safety
/// A non-null callback must be the process-lifetime Dart_PostCObject VM entry.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nexdesk_m2_cursor_port(
    viewer: u64,
    port: i64,
    send: Option<Post>,
) -> bool {
    crate::ffi_guard(false, || {
        let Some(viewer) = crate::preview::lookup(viewer) else {
            return false;
        };
        let Some(context) = &viewer.desktop else {
            return false;
        };
        port > 0 && context.cursor.subscribe(port, send)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;

    thread_local! {
        static EVENTS: RefCell<Vec<(i64, i32)>> = const { RefCell::new(Vec::new()) };
    }

    extern "C" fn record(port: i64, raw: *mut c_void) -> bool {
        // SAFETY: the test invokes this callback only from CursorPorts::post.
        let item = unsafe { &*raw.cast::<DartObject>() };
        if item.tag != 2 {
            return false;
        }
        // SAFETY: tag 2 selects the initialized int32 member of Dart_CObject.
        let value = unsafe { item.value.integer };
        EVENTS.with_borrow_mut(|events| events.push((port, value)));
        true
    }

    #[test]
    fn cursor_posts_allow_reentrant_registry_access() {
        static CURSOR: std::sync::OnceLock<CursorPorts> = std::sync::OnceLock::new();
        extern "C" fn unlocked(_: i64, _: *mut c_void) -> bool {
            CURSOR
                .get()
                .is_some_and(|cursor| cursor.0.try_lock().is_ok())
        }
        let cursor = CURSOR.get_or_init(CursorPorts::default);
        assert!(cursor.subscribe(1, Some(unlocked)));
        cursor.update(Some(2));
        assert_eq!(cursor.0.lock().expect("cursor").ports.len(), 1);
    }

    #[test]
    fn new_listeners_get_latest_shape_and_cancel_stops_notifications() {
        let cursor = CursorPorts::default();
        EVENTS.with_borrow_mut(Vec::clear);
        assert!(cursor.subscribe(3, Some(record)));
        cursor.update(Some(2));
        cursor.update(Some(2));
        assert!(cursor.subscribe(4, Some(record)));
        assert!(cursor.subscribe(3, None));
        cursor.update(Some(11));
        cursor.update(None);
        cursor.update(Some(u32::MAX));
        EVENTS.with_borrow(|events| assert_eq!(events, &[(3, 0), (3, 2), (4, 2), (4, 11), (4, 0)]));
    }

    #[test]
    fn temporary_and_embedded_cursor_states_reach_dart_separately() {
        let cursor = CursorPorts::default();
        EVENTS.with_borrow_mut(Vec::clear);
        cursor.update(Some(12));
        assert!(cursor.subscribe(7, Some(record)));
        for kind in [12, 1, 12, 11, u32::MAX] {
            cursor.update(Some(kind));
        }
        EVENTS.with_borrow(|events| {
            assert_eq!(events, &[(7, 12), (7, 1), (7, 12), (7, 11), (7, 0)]);
        });
    }

    #[test]
    fn download_directory_events_keep_utf8_paths() {
        extern "C" fn record_path(port: i64, raw: *mut c_void) -> bool {
            // SAFETY: post_string supplies a live Dart object and C string.
            let object = unsafe { &*raw.cast::<DartObject>() };
            port == 7
                && object.tag == 5
                && unsafe { CStr::from_ptr(object.value.string) } == c"/Downloads/接收"
        }
        assert!(post_string(7, record_path, c"/Downloads/接收"));
    }
}
