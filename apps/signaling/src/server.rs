use crate::{
    Registry, ServerOrigin, Service, api, credentials,
    ops_api::{self, Ops},
    store::Operation,
};
use ring::{
    hmac,
    rand::{SecureRandom, SystemRandom},
};
use std::{
    env, io,
    net::SocketAddr,
    path::{Path, PathBuf},
    sync::Arc,
};
use tokio::net::TcpListener;

#[derive(Clone, Copy, Default, PartialEq, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum AuthMode {
    #[default]
    PrivateKey,
    Saas,
}

impl AuthMode {
    pub fn read() -> io::Result<Self> {
        match env::var("NEXDESK_AUTH_MODE").as_deref() {
            Ok("private_key" | "") | Err(env::VarError::NotPresent) => Ok(Self::PrivateKey),
            Ok("saas") => Ok(Self::Saas),
            _ => Err(io::Error::other("invalid NEXDESK_AUTH_MODE")),
        }
    }
}

pub fn capacity(name: &str, default: u32) -> io::Result<u32> {
    match env::var(name) {
        Ok(value) if !value.is_empty() => value
            .parse::<u32>()
            .ok()
            .filter(|v| *v > 0)
            .ok_or_else(|| io::Error::other(format!("{name} must be a positive integer"))),
        Err(env::VarError::NotUnicode(_)) => Err(io::Error::other(format!("invalid {name}"))),
        _ => Ok(default),
    }
}

pub async fn init_admin(
    path: &Path,
    name: &str,
) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    api::text(name, 64).map_err(|_| io::Error::other("invalid username"))?;
    let password = env::var("NEXDESK_OPS_ADMIN_PASSWORD")
        .map_err(|_| io::Error::other("set NEXDESK_OPS_ADMIN_PASSWORD"))?;
    let hash = credentials::password_hash(password)
        .await
        .map_err(|_| io::Error::other("cannot hash admin password (8-1024 bytes required)"))?;
    let secret = match env::var("NEXDESK_OPS_ADMIN_TOTP").as_deref() {
        Ok("1") => Some(credentials::secret().map_err(|_| io::Error::other("TOTP unavailable"))?),
        Err(env::VarError::NotPresent) | Ok("" | "0") => None,
        _ => return Err(io::Error::other("NEXDESK_OPS_ADMIN_TOTP must be 0 or 1").into()),
    };
    let username = name.to_owned();
    let stored = secret.clone();
    Arc::new(Registry::open(path)?)
        .run(Operation::Write, move |db| {
            db.create_admin(&username, &hash, stored.as_deref())
        })
        .await
        .map_err(|_| {
            io::Error::other("cannot initialize administrator (check database and unique username)")
        })?;
    println!("Administrator initialized");
    if let Some(secret) = secret {
        println!("TOTP Base32: {secret}");
    }
    Ok(())
}

fn signing_key() -> io::Result<hmac::Key> {
    if let Ok(secret) = env::var("NEXDESK_OPS_TOKEN_SECRET")
        && !secret.is_empty()
    {
        if secret.trim().len() < 32 {
            return Err(io::Error::other(
                "NEXDESK_OPS_TOKEN_SECRET requires at least 32 bytes",
            ));
        }
        return Ok(hmac::Key::new(hmac::HMAC_SHA256, secret.as_bytes()));
    }
    let mut secret = [0; 32];
    SystemRandom::new()
        .fill(&mut secret)
        .map_err(|_| io::Error::other("randomness unavailable"))?;
    eprintln!(
        "Warning: NEXDESK_OPS_TOKEN_SECRET is unset. Operations sessions will expire at restart."
    );
    Ok(hmac::Key::new(hmac::HMAC_SHA256, &secret))
}

fn web_root(user: &Path) -> io::Result<Option<PathBuf>> {
    let Some(path) = env::var_os("NEXDESK_OPS_WEB_ROOT").filter(|v| !v.is_empty()) else {
        return Ok(None);
    };
    let root = PathBuf::from(path).canonicalize()?;
    if !root.is_dir() {
        return Err(io::Error::other("invalid operations web root"));
    }
    if let Ok(user) = user.canonicalize()
        && (user.starts_with(&root) || root.starts_with(user))
    {
        return Err(io::Error::other(
            "user and operations web roots must not overlap",
        ));
    }
    Ok(Some(root))
}

pub async fn start_ops(service: Arc<Service>) -> io::Result<Option<SocketAddr>> {
    let Some(address) = env::var("NEXDESK_OPS_LISTEN")
        .ok()
        .filter(|v| !v.is_empty())
    else {
        return Ok(None);
    };
    let listener =
        TcpListener::bind(address.parse::<SocketAddr>().map_err(io::Error::other)?).await?;
    let address = listener.local_addr()?;
    let origin = match env::var("NEXDESK_OPS_ORIGIN") {
        Ok(origin) if !origin.is_empty() => origin
            .parse::<ServerOrigin>()
            .map_err(io::Error::other)?
            .to_string(),
        _ => format!("http://{address}"),
    };
    if origin == service.origin.as_str() {
        return Err(io::Error::other("operations must use a separate origin"));
    }
    let key = signing_key()?;
    let web = web_root(&service.web)?;
    let mut shutdown = service.shutdown.subscribe();
    let router = ops_api::router(Arc::new(Ops {
        service,
        origin,
        key,
        web,
    }));
    tokio::spawn(async move {
        if let Err(error) = axum::serve(
            listener,
            router.into_make_service_with_connect_info::<SocketAddr>(),
        )
        .with_graceful_shutdown(async move {
            let _ = shutdown.wait_for(|stop| *stop).await;
        })
        .await
        {
            eprintln!("Operations listener stopped: {:?}", error.kind());
        }
    });
    Ok(Some(address))
}
