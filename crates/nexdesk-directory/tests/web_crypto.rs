//! Live interop with the actual TypeScript implementation when the web
//! toolchain is available. The fixed vectors in vault_crypto always run.
use std::{
    io::{BufRead, BufReader, Write},
    process::{Command, Stdio},
};

use nexdesk_directory::vault_crypto::*;
use serde_json::{Value, json};

#[test]
fn web_crypto_and_ring_exchange_envelopes_and_rewrap() -> Result<(), Box<dyn std::error::Error>> {
    let Ok(version) = Command::new("node")
        .args(["-p", "typeof process.features.typescript"])
        .output()
    else {
        return Ok(());
    };
    if !version.status.success() || String::from_utf8_lossy(&version.stdout).trim() != "string" {
        return Ok(());
    }
    let pair = create_ephemeral_key()?;
    let (avk, vault) = create_vault("desktop-密码")?;
    let item = encrypt_device_password(&avk, "123456789", "desktop-secret")?;
    let mut node = Command::new("node")
        .args([
            "--input-type=module",
            "-e",
            r#"
        import * as v from '../../apps/web/src/vault-crypto.ts';
        import {createInterface} from 'node:readline';
        import {deepEqual} from 'node:assert/strict';
        const input=createInterface({input:process.stdin})[Symbol.asyncIterator]();
        const read=async()=>JSON.parse((await input.next()).value);
        const {vault,item,publicKey}=await read();
        const key=await v.unwrapAvk(vault,'desktop-密码');
        deepEqual(await v.decryptDevicePassword(key,'123456789',item),'desktop-secret');
        const pair=await v.createEphemeralKey();
        console.log(JSON.stringify({
          publicKey:pair.ephemeral_pubkey,
          wrapped:await v.wrapAvk(key,'web-密码'),
          sealed:await v.sealAvk(key,publicKey),
          item:await v.encryptDevicePassword(key,'123456789','web-secret')
        }));
        deepEqual(await v.unsealAvk(pair.privateKey,await read()),key);
    "#,
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    let mut stdin = node.stdin.take().unwrap();
    writeln!(
        stdin,
        "{}",
        json!({"publicKey":pair.ephemeral_pubkey,"vault":vault,"item":item})
    )?;
    let line = BufReader::new(node.stdout.take().unwrap())
        .lines()
        .next()
        .unwrap()?;
    let mut reply: Value = serde_json::from_str(&line)?;
    let sealed = seal_avk(&avk, reply["publicKey"].as_str().unwrap())?;
    writeln!(stdin, "{}", json!(sealed))?;
    drop(stdin);
    assert!(node.wait()?.success());
    assert_eq!(avk, unseal_avk(pair, reply["sealed"].as_str().unwrap())?);
    assert_eq!(
        avk,
        unwrap_avk(
            &serde_json::from_value(reply["wrapped"].take())?,
            "web-密码"
        )?
    );
    assert_eq!(
        &*decrypt_device_password(
            &avk,
            "123456789",
            &serde_json::from_value(reply["item"].take())?
        )?,
        "web-secret"
    );
    Ok(())
}
