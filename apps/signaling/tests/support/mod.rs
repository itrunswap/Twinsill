//! Black-box tests use the shipped binary, two ephemeral loopback ports and a
//! fresh database. Keep the HTTP/WS client test-only and dependency-free.
#![forbid(unsafe_code)]
use base64::{
    Engine,
    engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD},
};
use nexdesk_directory::{PROTOCOL_VERSION, registration_message};
use ring::{
    rand::{SecureRandom, SystemRandom},
    signature::{Ed25519KeyPair, KeyPair},
};
use serde_json::{Value, json};
use std::{
    io::{BufRead, BufReader, Read, Write},
    net::{SocketAddr, TcpStream},
    process::{Child, Command, Stdio},
    time::Duration,
};
use tempfile::TempDir;

pub const APP: &str = env!("CARGO_BIN_EXE_twinsill-signaling");

pub struct Server {
    child: Child,
    pub dir: TempDir,
    pub user: Client,
    pub ops: Client,
    pub password: String,
}

pub fn random() -> String {
    let mut bytes = [0; 32];
    SystemRandom::new().fill(&mut bytes).unwrap();
    URL_SAFE_NO_PAD.encode(bytes)
}

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

impl Server {
    pub fn new() -> Self {
        Self::launch(&[("NEXDESK_AUTH_MODE", "saas")])
    }

    pub fn launch(config: &[(&str, &str)]) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("control.sqlite3");
        let password = random();
        let init = Command::new(APP)
            .arg("init-ops-admin")
            .arg(&db)
            .arg("root")
            .env("NEXDESK_OPS_ADMIN_PASSWORD", &password)
            .env("NEXDESK_OPS_ADMIN_TOTP", "0")
            .output()
            .unwrap();
        assert!(init.status.success());
        for root in ["user", "ops"] {
            let path = dir.path().join(root);
            std::fs::create_dir(&path).unwrap();
            std::fs::write(path.join("index.html"), root).unwrap();
            std::fs::write(path.join("face.woff2"), "font").unwrap();
        }
        std::fs::write(dir.path().join("secret"), "private").unwrap();
        let mut cmd = Command::new(APP);
        for (key, _) in std::env::vars_os() {
            if key.to_string_lossy().starts_with("NEXDESK_") {
                cmd.env_remove(key);
            }
        }
        let mut child = cmd
            .env("NEXDESK_SIGNAL_LISTEN", "127.0.0.1:0")
            .env("NEXDESK_OPS_LISTEN", "127.0.0.1:0")
            .env("NEXDESK_SIGNAL_DB", db)
            .env("NEXDESK_WEB_ROOT", dir.path().join("user"))
            .env("NEXDESK_OPS_WEB_ROOT", dir.path().join("ops"))
            .env("NEXDESK_OPS_TOKEN_SECRET", random())
            .env("NEXDESK_TURN_URLS", "turn:localhost:3478")
            .env("NEXDESK_TURN_SECRET", random())
            .envs(config.iter().copied())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let mut stdout = BufReader::new(child.stdout.take().unwrap()).lines();
        let mut next = |event: &str| {
            let line = stdout
                .next()
                .expect("server exited during startup")
                .unwrap();
            let info: Value = serde_json::from_str(&line).unwrap();
            assert_eq!(info["event"], event);
            let addr = info["listen"].as_str().unwrap().parse().unwrap();
            Client {
                addr,
                origin: format!("http://{addr}"),
                token: String::new(),
                prefix: if event == "ready" {
                    "/api/v1"
                } else {
                    "/ops/api/v1"
                },
            }
        };
        let user = next("ready");
        let ops = next("ops_ready");
        Self {
            child,
            dir,
            user,
            ops,
            password,
        }
    }

    pub fn admin(&self) -> Client {
        let result = self.ops.post(
            "/auth/login",
            json!({"username":"root","password":self.password}),
        );
        self.ops.authorized(&result)
    }

    pub fn db(&self) -> rusqlite::Connection {
        rusqlite::Connection::open(self.dir.path().join("control.sqlite3")).unwrap()
    }
}

pub struct Response {
    pub status: u16,
    pub headers: String,
    pub body: String,
}

impl Response {
    pub fn json(self, status: u16) -> Value {
        assert_eq!(self.status, status, "unexpected HTTP status");
        serde_json::from_str(&self.body).expect("response must be JSON")
    }
    pub fn cookies(&self) -> String {
        self.headers
            .lines()
            .filter_map(|l| l.strip_prefix("set-cookie: "))
            .filter_map(|s| s.split(';').next())
            .collect::<Vec<_>>()
            .join("; ")
    }
}

#[derive(Clone)]
pub struct Client {
    addr: SocketAddr,
    pub origin: String,
    pub token: String,
    prefix: &'static str,
}

impl Client {
    pub fn authorized(&self, result: &Value) -> Self {
        Self {
            token: result["access_token"].as_str().unwrap().to_owned(),
            ..self.clone()
        }
    }
    pub fn register(&self, email: &str, pass: &str) -> (Client, Value) {
        let data = self.post("/auth/register", registration(email, pass));
        (self.authorized(&data), data)
    }

    fn connect(&self) -> TcpStream {
        let s = TcpStream::connect_timeout(&self.addr, Duration::from_secs(5)).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(30))).unwrap();
        s.set_write_timeout(Some(Duration::from_secs(5))).unwrap();
        s
    }

    pub fn raw(&self, method: &str, path: &str, body: Value, extra: &str) -> Response {
        let mut stream = self.connect();
        let data = if body.is_null() {
            String::new()
        } else {
            body.to_string()
        };
        let mut headers = String::new();
        if !self.token.is_empty() {
            headers.push_str(&format!("Authorization: Bearer {}\r\n", self.token));
        }
        if !self.origin.is_empty() {
            headers.push_str(&format!("Origin: {}\r\n", self.origin));
        }
        // Bodyless handlers may reply before a separate body write. Send the
        // whole request together and don't wait for EOF after a framed reply.
        let request = format!(
            "{method} {path} HTTP/1.1\r\nHost: {}\r\nConnection: close\r\n\
             {headers}{extra}Content-Type: application/json\r\nContent-Length: {}\r\n\r\n{data}",
            self.addr,
            data.len()
        );
        stream.write_all(request.as_bytes()).unwrap();
        let mut reader = BufReader::new(stream);
        let mut headers = String::new();
        while !headers.ends_with("\r\n\r\n") {
            assert_ne!(
                reader.read_line(&mut headers).unwrap(),
                0,
                "short HTTP headers"
            );
        }
        let status = headers.split_whitespace().nth(1).unwrap().parse().unwrap();
        let length = headers.lines().find_map(|line| {
            let (name, value) = line.split_once(':')?;
            name.eq_ignore_ascii_case("content-length")
                .then(|| value.trim().parse::<usize>().unwrap())
        });
        let mut body = Vec::new();
        if let Some(length) = length {
            body.resize(length, 0);
            reader.read_exact(&mut body).unwrap();
        } else {
            reader.read_to_end(&mut body).unwrap();
        }
        Response {
            status,
            headers,
            body: String::from_utf8(body).unwrap(),
        }
    }
    pub fn request(&self, method: &str, path: &str, body: Value) -> Response {
        self.raw(method, &format!("{}{path}", self.prefix), body, "")
    }
    pub fn get(&self, path: &str) -> Value {
        self.request("GET", path, Value::Null).json(200)
    }
    pub fn post(&self, path: &str, body: Value) -> Value {
        self.request("POST", path, body).json(200)
    }
    pub fn patch(&self, path: &str, body: Value) -> Value {
        self.request("PATCH", path, body).json(200)
    }
    pub fn delete(&self, path: &str) -> Value {
        self.request("DELETE", path, Value::Null).json(200)
    }
    pub fn watch(&self) -> Socket {
        Socket::open(
            self,
            "/api/v1/ws/user",
            &format!(
                "Origin: {}\r\nAuthorization: Bearer {}\r\n",
                self.origin, self.token
            ),
        )
    }
}

pub fn registration(email: &str, password: &str) -> Value {
    json!({"email":email,"password":password,"display_name":"Tester","client_kind":"desktop","client_label":"Windows",
        "vault_salt":"salt","vault_kdf_ver":1,"wrapped_avk":"opaque","wrapped_avk_iv":"iv"})
}

pub struct Socket(BufReader<TcpStream>);

impl Socket {
    pub fn open(client: &Client, path: &str, headers: &str) -> Self {
        let mut stream = client.connect();
        stream
            .set_read_timeout(Some(Duration::from_secs(3)))
            .unwrap();
        let key = STANDARD.encode(&random().as_bytes()[..16]);
        write!(stream,"GET {path} HTTP/1.1\r\nHost: {}\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n{headers}\r\n",client.addr).unwrap();
        let mut reader = BufReader::new(stream);
        let mut line = String::new();
        reader.read_line(&mut line).unwrap();
        assert!(line.starts_with("HTTP/1.1 101"), "{line}");
        loop {
            line.clear();
            assert_ne!(reader.read_line(&mut line).unwrap(), 0);
            if line == "\r\n" {
                break;
            }
        }
        Self(reader)
    }
    pub fn send(&mut self, msg: Value) {
        let data = msg.to_string().into_bytes();
        let mut frame = vec![129];
        if data.len() < 126 {
            frame.push(128 + data.len() as u8);
        } else {
            frame.push(254);
            frame.extend(u16::try_from(data.len()).unwrap().to_be_bytes());
        }
        let mut mask = [0; 4];
        SystemRandom::new().fill(&mut mask).unwrap();
        frame.extend(mask);
        frame.extend(data.iter().enumerate().map(|(i, b)| b ^ mask[i % 4]));
        self.0.get_mut().write_all(&frame).unwrap();
    }
    pub fn recv(&mut self) -> Value {
        loop {
            let mut header = [0; 2];
            self.0.read_exact(&mut header).unwrap();
            let mut len = header[1] as usize;
            if len == 126 {
                let mut extended = [0; 2];
                self.0.read_exact(&mut extended).unwrap();
                len = u16::from_be_bytes(extended) as usize;
            }
            let mut payload = vec![0; len];
            self.0.read_exact(&mut payload).unwrap();
            match header[0] & 15 {
                9 | 10 => continue,
                8 => return Value::Null,
                1 => return serde_json::from_slice(&payload).unwrap(),
                _ => panic!("unexpected WS frame"),
            }
        }
    }
}

pub struct Host {
    pub key: Ed25519KeyPair,
    identity: String,
}

impl Host {
    pub fn new() -> Self {
        let key = Ed25519KeyPair::generate_pkcs8(&SystemRandom::new()).unwrap();
        Self {
            key: Ed25519KeyPair::from_pkcs8(key.as_ref()).unwrap(),
            identity: random(),
        }
    }

    pub fn connect(
        &self,
        client: &Client,
        meta: Option<Value>,
        enrollment: Option<&str>,
    ) -> (Socket, Value) {
        let mut headers = format!(
            "{}: {}\r\n",
            nexdesk_core::PAIRING_HEADER,
            nexdesk_core::SCOPED_PAIRING_VERSION
        );
        if let Some(meta) = meta {
            headers.push_str(&format!(
                "x-nexdesk-host-meta: {}\r\n",
                URL_SAFE_NO_PAD.encode(meta.to_string())
            ));
        }
        self.register(client, enrollment, &headers)
    }

    pub fn detailed(&self, client: &Client, enrollment: Option<&str>) -> Value {
        self.register(
            client,
            enrollment,
            &format!(
                "{}: {}\r\n",
                nexdesk_directory::ENROLLMENT_HEADER,
                nexdesk_directory::ENROLLMENT_VERSION
            ),
        )
        .1
    }

    fn register(
        &self,
        client: &Client,
        enrollment: Option<&str>,
        headers: &str,
    ) -> (Socket, Value) {
        let mut ws = Socket::open(client, "/api/v1/host", headers);
        let challenge = ws.recv();
        let key = URL_SAFE_NO_PAD.encode(self.key.public_key().as_ref());
        let msg = registration_message(
            &client.origin.parse().unwrap(),
            challenge["nonce"].as_str().unwrap(),
            &key,
            &self.identity,
        );
        ws.send(json!({"type":"register","version":PROTOCOL_VERSION,"key":key,"identity":self.identity,
            "signature":URL_SAFE_NO_PAD.encode(self.key.sign(&msg).as_ref()),"enrollment":enrollment}));
        let reply = ws.recv();
        (ws, reply)
    }

    pub fn proof(&self, client: &Client, device: &str) -> Value {
        let nonce = client.post("/user/devices/bind-challenge", json!({"device_id":device}));
        let nonce = nonce["nonce"].as_str().unwrap();
        let me = client.get("/user/me");
        let id = me["id"].as_str().unwrap();
        let data = format!(
            "nexdesk/directory/bind/v1\n{}\n{id}\n{device}\n{nonce}",
            client.origin
        );
        json!({"device_id":device,"nonce":nonce,"signature":URL_SAFE_NO_PAD.encode(self.key.sign(data.as_bytes()).as_ref()),
            "alias":"My PC","group_name":"Test","unattended":false})
    }
}
