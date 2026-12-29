#![forbid(unsafe_code)]

use std::{fmt, net::IpAddr, str::FromStr, time::Duration};

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use nexdesk_core::DeviceId;
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::Value;

pub mod account;
mod proxy;
pub mod vault_crypto;
pub use account::AccountClient;
pub use proxy::DirectoryProxy;

pub const PROTOCOL_VERSION: u16 = 1;
pub const ROUTE_ISSUE_HEADER: &str = "x-nexdesk-route-issue";
pub const REGISTRY_NOT_READY: &str = "registry-not-ready";
// Negotiate registration errors on the WebSocket upgrade. Legacy v1 hosts
// reject unknown JSON fields, including extra fields on the challenge.
pub const ENROLLMENT_HEADER: &str = "x-nexdesk-enrollment";
pub const ENROLLMENT_VERSION: &str = "1";
pub const BODY_LIMIT: usize = 80 * 1024;
pub const SOCKET_LIMIT: usize = BODY_LIMIT + 4096;

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ServerOrigin(String);

impl FromStr for ServerOrigin {
    type Err = DirectoryError;

    fn from_str(value: &str) -> Result<Self, Self::Err> {
        let value = value.trim();
        if value.len() > 512 || value.chars().any(char::is_control) {
            return Err(DirectoryError::Origin);
        }
        let url = reqwest::Url::parse(value).map_err(|_| DirectoryError::Origin)?;
        let Some(host) = url.host_str() else {
            return Err(DirectoryError::Origin);
        };
        let loopback = host == "localhost"
            || host
                .trim_matches(['[', ']'])
                .parse::<IpAddr>()
                .is_ok_and(|ip| ip.is_loopback());
        if !(url.scheme() == "https" || url.scheme() == "http" && loopback)
            || !url.username().is_empty()
            || url.password().is_some()
            || url.path() != "/"
            || url.query().is_some()
            || url.fragment().is_some()
        {
            return Err(DirectoryError::Origin);
        }
        Ok(Self(url.origin().ascii_serialization()))
    }
}

impl fmt::Display for ServerOrigin {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl ServerOrigin {
    pub fn as_str(&self) -> &str {
        &self.0
    }

    pub fn websocket(&self) -> String {
        format!("{}/api/v1/host", self.0.replacen("http", "ws", 1))
    }
}

#[derive(Debug, thiserror::Error)]
pub enum DirectoryError {
    #[error("enter an HTTPS directory origin, or an HTTP loopback origin for development")]
    Origin,
    #[error("the configured directory proxy is unavailable")]
    Proxy,
    #[error("unable to reach the device directory")]
    Unreachable,
    #[error("this device is offline or unavailable")]
    Offline,
    #[error("the directory declined the request")]
    Declined,
    #[error("the remote device rejected the pairing credentials")]
    Rejected,
    #[error("the directory or device rejected the request format")]
    BadRequest,
    #[error("the controller and host must support authenticated TURN")]
    UpgradeRequired,
    #[error("the directory or device is busy")]
    Busy,
    #[error("the directory request limit was reached")]
    RateLimited,
    #[error("the directory or its upstream service is temporarily unavailable")]
    Unavailable,
    #[error("the device registry is not ready")]
    NotReady,
    #[error("the directory could not forward the request or the host is unavailable")]
    ForwardUnavailable,
    #[error("the connection request expired")]
    Expired,
    #[error("the directory returned an invalid response")]
    InvalidResponse,
}

#[derive(Clone, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct RemoteIdentity {
    pub origin: String,
    pub device: String,
}

impl RemoteIdentity {
    pub fn new(origin: &ServerOrigin, device: &DeviceId) -> Self {
        Self {
            origin: origin.to_string(),
            device: device.to_string(),
        }
    }
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct IceServer {
    pub urls: Vec<String>,
    #[serde(default)]
    pub username: String,
    #[serde(default)]
    pub credential: String,
}

#[derive(Clone, Default, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct IceConfiguration {
    pub servers: Vec<IceServer>,
    #[serde(default)]
    pub relay_only: bool,
}

impl IceConfiguration {
    pub fn valid_for(&self, origin: &ServerOrigin) -> bool {
        // ServerOrigin only permits HTTP for loopback development. An HTTPS
        // directory cannot grant itself an exception through the response.
        let allow_private = origin.as_str().starts_with("http://")
            || std::env::var("NEXDESK_ALLOW_PRIVATE_ICE").as_deref() == Ok("1");
        self.validate(allow_private)
    }

    pub fn valid(&self) -> bool {
        self.validate(false)
    }

    fn validate(&self, allow_private: bool) -> bool {
        self.servers.len() <= 8
            && self.servers.iter().all(|server| {
                (1..=4).contains(&server.urls.len())
                    && server
                        .urls
                        .iter()
                        .all(|url| ice_url_allowed(url, allow_private))
                    && server.username.len() <= 256
                    && server.credential.len() <= 256
            })
            && (!self.relay_only
                || self.servers.iter().any(|server| {
                    server
                        .urls
                        .iter()
                        .any(|url| url.starts_with("turn:") || url.starts_with("turns:"))
                }))
    }
}

/// Validate syntax for locally supplied server configuration.
pub fn valid_ice_url(value: &str) -> bool {
    ice_url_allowed(value, true)
}

fn ice_url_allowed(value: &str, allow_private: bool) -> bool {
    if value.len() > 256 || !value.is_ascii() {
        return false;
    }
    let Some((scheme @ ("stun" | "stuns" | "turn" | "turns"), endpoint)) = value.split_once(':')
    else {
        return false;
    };
    let address = match endpoint.split_once('?') {
        Some((address, "transport=udp" | "transport=tcp"))
            if matches!(scheme, "turn" | "turns") =>
        {
            address
        }
        Some(_) => return false,
        None => endpoint,
    };
    let (host, port) = if let Some(rest) = address.strip_prefix('[') {
        let Some((host, suffix)) = rest.split_once(']') else {
            return false;
        };
        if host.parse::<std::net::Ipv6Addr>().is_err()
            || !(suffix.is_empty() || suffix.starts_with(':'))
        {
            return false;
        }
        (host, suffix.strip_prefix(':'))
    } else {
        address
            .split_once(':')
            .map_or((address, None), |(host, port)| (host, Some(port)))
    };
    if port.is_some_and(|p| {
        !p.bytes().all(|b| b.is_ascii_digit()) || !matches!(p.parse::<u16>(), Ok(1..))
    }) {
        return false;
    }
    if let Ok(ip) = host.parse::<IpAddr>() {
        let ip = ip.to_canonical();
        return allow_private
            || !(ip.is_loopback()
                || ip.is_unspecified()
                || ip.is_multicast()
                || match ip {
                    IpAddr::V4(addr) => {
                        addr.is_link_local() || addr.is_private() || addr.is_broadcast()
                    }
                    IpAddr::V6(addr) => addr.is_unicast_link_local() || addr.is_unique_local(),
                });
    }

    // Only DNS labels are accepted. A numeric last label can be interpreted as
    // an abbreviated, octal or hexadecimal IPv4 address by a downstream parser.
    let host = host.strip_suffix('.').unwrap_or(host);
    let last = host.rsplit('.').next().unwrap_or_default();
    host.len() <= 253
        && !last.bytes().all(|b| b.is_ascii_digit())
        && !last
            .strip_prefix("0x")
            .or_else(|| last.strip_prefix("0X"))
            .is_some_and(|v| v.bytes().all(|b| b.is_ascii_hexdigit()))
        && (allow_private || !last.eq_ignore_ascii_case("localhost"))
        && host.split('.').all(|part| {
            (1..=63).contains(&part.len())
                && !part.starts_with('-')
                && !part.ends_with('-')
                && part.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        })
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OpenRequest {
    pub version: u16,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DevicePresence {
    pub online: bool,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SessionRoute {
    pub id: String,
    pub ice: IceConfiguration,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pairing: Option<u8>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Registration {
    pub version: u16,
    pub identity: String,
    pub key: String,
    pub signature: String,
    pub enrollment: Option<String>,
}

pub fn registration_message(
    origin: &ServerOrigin,
    nonce: &str,
    key: &str,
    identity: &str,
) -> Vec<u8> {
    format!("nexdesk/directory/register/v1\n{origin}\n{nonce}\n{key}\n{identity}").into_bytes()
}

pub fn token_bytes<const SIZE: usize>(encoded: &str) -> Option<[u8; SIZE]> {
    if encoded.len() != (SIZE * 4).div_ceil(3) {
        return None;
    }
    URL_SAFE_NO_PAD.decode(encoded).ok()?.try_into().ok()
}

#[derive(Clone, Copy, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum PairStep {
    Start,
    StartScoped,
    Authenticate,
    Finish,
    FinishScoped,
}

impl PairStep {
    fn path(self) -> &'static str {
        match self {
            Self::Start | Self::StartScoped => "start",
            Self::Authenticate => "authenticate",
            Self::Finish | Self::FinishScoped => "finish",
        }
    }
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RoutedRequest {
    pub call: u64,
    pub flow: String,
    pub source: IpAddr,
    pub step: PairStep,
    pub ice: IceConfiguration,
    pub body: Value,
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum ToHost {
    Challenge { nonce: String },
    Registered { device: String },
    Request(RoutedRequest),
    EnrollmentRequired,
    EnrollmentInvalid,
    EnrollmentLimited,
    EnrollmentUnavailable,
    Revoked,
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum FromHost {
    Register(Registration),
    Reply { call: u64, status: u16, body: Value },
}

pub struct DirectoryClient {
    origin: ServerOrigin,
    http: reqwest::Client,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum DirectoryHealth {
    Ready,
    NotReady,
    Unreachable,
    Timeout,
    Tls,
    InvalidResponse,
    Incompatible,
}

impl DirectoryClient {
    pub fn new(origin: ServerOrigin) -> Result<Self, DirectoryError> {
        Self::with_proxy(origin, None)
    }

    pub fn with_proxy(
        origin: ServerOrigin,
        proxy: Option<&DirectoryProxy>,
    ) -> Result<Self, DirectoryError> {
        let mut builder = reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none());
        if let Some(proxy) = proxy {
            builder = builder.proxy(proxy.http_proxy()?);
        }
        let http = builder.build().map_err(|_| DirectoryError::Unreachable)?;
        Ok(Self { origin, http })
    }

    pub fn origin(&self) -> &ServerOrigin {
        &self.origin
    }

    pub async fn health(&self) -> DirectoryHealth {
        #[derive(Deserialize)]
        struct Health {
            ok: bool,
            protocol: u16,
        }

        let response = self
            .http
            .get(format!("{}/readyz", self.origin))
            .timeout(Duration::from_secs(5))
            .send()
            .await;
        let response = match response {
            Ok(response) => response,
            Err(error) if error.is_timeout() => return DirectoryHealth::Timeout,
            Err(error) => {
                let mut cause = std::error::Error::source(&error);
                while let Some(error) = cause {
                    if error
                        .downcast_ref::<std::io::Error>()
                        .is_some_and(|error| error.kind() == std::io::ErrorKind::InvalidData)
                    {
                        return DirectoryHealth::Tls;
                    }
                    cause = error.source();
                }
                return DirectoryHealth::Unreachable;
            }
        };
        match response.status().as_u16() {
            503 => return DirectoryHealth::NotReady,
            404 | 426 => return DirectoryHealth::Incompatible,
            _ => {}
        }
        match read_json::<Health>(response).await {
            Ok(Health { ok: true, protocol }) if protocol == PROTOCOL_VERSION => {
                DirectoryHealth::Ready
            }
            Ok(Health { ok: true, .. }) => DirectoryHealth::Incompatible,
            _ => DirectoryHealth::InvalidResponse,
        }
    }

    pub async fn open(&self, device: &DeviceId) -> Result<SessionRoute, DirectoryError> {
        let route: SessionRoute = self
            .post(
                &format!("/api/v1/devices/{device}/session"),
                &OpenRequest {
                    version: PROTOCOL_VERSION,
                },
                10,
            )
            .await?;
        if token_bytes::<32>(&route.id).is_none()
            || !route.ice.valid_for(&self.origin)
            || route
                .pairing
                .is_some_and(|version| version != nexdesk_core::SCOPED_PAIRING_VERSION)
        {
            return Err(DirectoryError::InvalidResponse);
        }
        Ok(route)
    }

    pub async fn presence(&self, device: &DeviceId) -> Result<DevicePresence, DirectoryError> {
        let response = self
            .http
            .get(format!("{}/api/v1/devices/{device}/presence", self.origin))
            .timeout(Duration::from_secs(5))
            .send()
            .await
            .map_err(|_| DirectoryError::Unreachable)?;
        read_json(response).await
    }

    pub async fn pair<T: Serialize, R: DeserializeOwned>(
        &self,
        route: &SessionRoute,
        step: PairStep,
        body: &T,
    ) -> Result<R, DirectoryError> {
        if token_bytes::<32>(&route.id).is_none() {
            return Err(DirectoryError::InvalidResponse);
        }
        let timeout = match step {
            PairStep::Start | PairStep::StartScoped | PairStep::Authenticate => 10,
            PairStep::Finish | PairStep::FinishScoped => 45,
        };
        self.post(
            &format!("/api/v1/sessions/{}/{}", route.id, step.path()),
            body,
            timeout,
        )
        .await
        .map_err(|error| match error {
            // Route admission and presence use 429 for directory limits.
            // After admission the host uses 429 for a busy pairing slot.
            DirectoryError::RateLimited => DirectoryError::Busy,
            DirectoryError::Unavailable => DirectoryError::ForwardUnavailable,
            other => other,
        })
    }

    async fn post<T: Serialize, R: DeserializeOwned>(
        &self,
        path: &str,
        body: &T,
        timeout: u64,
    ) -> Result<R, DirectoryError> {
        let response = self
            .http
            .post(format!("{}{path}", self.origin))
            .header(
                nexdesk_core::PAIRING_HEADER,
                nexdesk_core::SCOPED_PAIRING_VERSION.to_string(),
            )
            .json(body)
            .timeout(Duration::from_secs(timeout))
            .send()
            .await
            .map_err(|_| DirectoryError::Unreachable)?;
        if response.status().as_u16() == 503
            && response
                .headers()
                .get(ROUTE_ISSUE_HEADER)
                .is_some_and(|issue| issue == REGISTRY_NOT_READY)
        {
            return Err(DirectoryError::NotReady);
        }
        read_json(response).await
    }
}

fn check_status(status: u16) -> Result<(), DirectoryError> {
    use DirectoryError::*;
    Err(match status {
        200 => return Ok(()),
        400 => BadRequest,
        401 => Rejected,
        403 => Declined,
        404 => Offline,
        409 => Busy,
        410 => Expired,
        426 => UpgradeRequired,
        429 => RateLimited,
        502 | 504 => Unreachable,
        503 => Unavailable,
        _ => InvalidResponse,
    })
}

async fn read_json<R: DeserializeOwned>(
    mut response: reqwest::Response,
) -> Result<R, DirectoryError> {
    check_status(response.status().as_u16())?;
    let mut bytes = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|_| DirectoryError::Unreachable)?
    {
        if chunk.len() > BODY_LIMIT - bytes.len() {
            return Err(DirectoryError::InvalidResponse);
        }
        bytes.extend_from_slice(&chunk);
    }
    serde_json::from_slice(&bytes).map_err(|_| DirectoryError::InvalidResponse)
}

#[cfg(test)]
mod tests {
    use super::{IceConfiguration, IceServer, ice_url_allowed, valid_ice_url};

    #[test]
    fn directory_failures_distinguish_capacity_and_readiness() {
        use super::{DirectoryError::*, check_status};
        assert!(matches!(check_status(409), Err(Busy)));
        assert!(matches!(check_status(429), Err(RateLimited)));
        assert!(matches!(check_status(503), Err(Unavailable)));
        assert!(matches!(check_status(504), Err(Unreachable)));
        assert!(matches!(check_status(404), Err(Offline)));
    }

    #[test]
    fn invalid_ice_authorities_and_ports_are_never_accepted() {
        for url in [
            "turn::3478",
            "stun:host:0",
            "stun:host:65536",
            "turn:host:",
            "turn:user@host:80",
            "turn:foo:1:2",
            "turn:host:+80",
            "stun:fe80::1",
            "turn:[::1]stuff",
            "stun:[not-ip]",
            "turn:host/other",
            "turn:a..b",
            "turn:127.1",
            "stun:2130706433",
            "turn:0x7f000001",
            "stun:0177.0.0.1",
            "turn:127.0.0.1.",
            "turn:foo%00",
            "stun:[fe80::1%25en0]",
        ] {
            assert!(!valid_ice_url(url), "{url}");
        }
    }

    #[test]
    fn private_ice_requires_local_development_or_an_explicit_exception() {
        for host in [
            "127.0.0.2",
            "0.0.0.0",
            "224.0.0.1",
            "169.254.169.254",
            "192.168.1.1",
            "[::1]",
            "[::]",
            "[ff02::1]",
            "[febf::1]",
            "[fe80::1]",
            "[fc00::1]",
            "[::ffff:127.0.0.1]",
            "[::ffff:169.254.169.254]",
            "LOCALHOST.",
        ] {
            let url = format!("turn:{host}:3478?transport=udp");
            assert!(!ice_url_allowed(&url, false), "{url}");
            assert!(ice_url_allowed(&url, true), "{url}");
        }
        assert!(ice_url_allowed("stun:8.8.8.8:3478", false));
        assert!(ice_url_allowed("turns:[2001:db8::1]:5349", false));
        let ice = IceConfiguration {
            servers: vec![IceServer {
                urls: vec!["stun:127.0.0.1:3478".into()],
                username: String::new(),
                credential: String::new(),
            }],
            relay_only: false,
        };
        assert!(!ice.valid());
        for origin in ["http://localhost", "http://127.1.2.3", "http://[::1]"] {
            assert!(ice.valid_for(&origin.parse().unwrap()));
        }
        assert_eq!(
            ice.valid_for(&"https://service.example".parse().unwrap()),
            std::env::var("NEXDESK_ALLOW_PRIVATE_ICE").as_deref() == Ok("1")
        );
    }

    #[test]
    fn each_ice_entry_has_one_transport() {
        assert!(valid_ice_url("stun:relay.example.test:3478"));
        assert!(valid_ice_url("turn:relay.example.test:3478?transport=udp"));
        assert!(valid_ice_url("turns:[2001:db8::1]:5349?transport=tcp"));
        assert!(!valid_ice_url(
            "turn:relay.example.test:3478?transport=udp,turn:relay.example.test:3478?transport=tcp",
        ));
        assert!(!valid_ice_url("turn:relay.example.test?transport=invalid"));
    }
}
