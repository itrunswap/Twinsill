#![forbid(unsafe_code)]

#[cfg(feature = "native")]
mod lan;
pub mod pairing;

#[cfg(feature = "native")]
pub use lan::{
    ConnectedDesktop, ConnectedViewer, DesktopAnswer, DesktopConnection, DesktopOffer,
    DesktopRequest, FileTransferPeer, LanTrust, SessionError, connect, connect_desktop,
    connect_routed, connect_routed_with_fallback, connect_via_directory,
    connect_via_directory_with_fallback, ice_options, may_switch_to_webrtc,
};
#[cfg(feature = "native")]
pub mod collaboration;
pub mod control;
#[cfg(feature = "preferences")]
pub mod controller;
#[cfg(feature = "native")]
pub mod discovery;
pub mod envelope;
#[cfg(feature = "native")]
pub mod native_ice;
#[cfg(feature = "native")]
mod native_ice_diagnostics;
#[cfg(feature = "preferences")]
pub mod preferences;
#[cfg(feature = "native")]
pub use native_ice_diagnostics::NativeIceLog;
#[cfg(feature = "native")]
pub mod pointer;
#[cfg(feature = "native")]
pub mod rpc;
pub mod terminal;
pub mod transport;
