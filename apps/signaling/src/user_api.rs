use crate::{
    DeviceId, Service,
    api::{Access, Api, Fault, Input, token},
    store::{BindProof, Binding, Operation::*, VaultItem},
};
use axum::{
    Json, Router,
    extract::Path,
    routing::{get, patch, post},
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::sync::Arc;

pub fn routes() -> Router<Arc<Service>> {
    Router::new()
        .route("/me", get(me))
        .route("/devices", get(devices))
        .route("/devices/bind-challenge", post(challenge))
        .route("/devices/bind", post(bind))
        .route("/devices/{id}", patch(update).delete(unbind))
        .route(
            "/vault/{id}",
            get(vault).put(put_vault).delete(delete_vault),
        )
}

async fn me(access: Access) -> Api<Json<Value>> {
    access.run(Read, |db, p| db.user(&p.user).map(Json)).await
}

pub fn online(service: &Service, devices: &mut [Value]) -> Api<()> {
    let live = service.live.lock().map_err(|_| Fault::busy())?;
    for item in devices {
        let id = item["device_id"]
            .as_str()
            .and_then(|s| s.parse::<DeviceId>().ok())
            .ok_or_else(Fault::busy)?;
        item["online"] = live.devices.contains_key(&id).into();
    }
    Ok(())
}

async fn devices(access: Access) -> Api<Json<Value>> {
    let mut devices = access.run(Read, |db, p| db.devices(&p.user)).await?;
    online(&access.service, &mut devices)?;
    Ok(Json(json!({"devices":devices})))
}

#[derive(Deserialize)]
struct Challenge {
    device_id: String,
}

async fn challenge(access: Access, Input(form): Input<Challenge>) -> Api<Json<Value>> {
    let device = form
        .device_id
        .parse::<DeviceId>()
        .map_err(|_| Fault::invalid())?
        .to_string();
    let nonce = token()?;
    access
        .run(Write, move |db, p| {
            db.challenge(&p.user, &device, &nonce)?;
            Ok(Json(json!({"nonce":nonce,"expires_in":300})))
        })
        .await
}

async fn bind(access: Access, Input(proof): Input<BindProof>) -> Api<Json<Value>> {
    let device = proof.device_id.clone();
    let origin = access.service.origin.to_string();
    let event_device = device.clone();
    access
        .run_then(
            Directory,
            move |db, p| {
                let previous = db.bind(&p.user, &origin, proof)?;
                Ok((p.user, previous))
            },
            move |s, (owner, previous)| {
                if let Some(old) = previous {
                    s.binding_changed(old, &event_device, "unbind");
                }
                s.binding_changed(
                    owner,
                    &event_device,
                    if previous.is_some() {
                        "transfer"
                    } else {
                        "bind"
                    },
                );
            },
        )
        .await?;
    Ok(Json(json!({"ok":true,"device_id":device})))
}

async fn update(
    access: Access,
    Path(id): Path<String>,
    Input(fields): Input<Binding>,
) -> Api<Json<Value>> {
    access
        .run_then(
            Write,
            move |db, p| {
                db.patch_binding(&p.user, &id, fields)?;
                Ok((p.user, id))
            },
            |s, (owner, id)| s.binding_changed(owner, id, "update"),
        )
        .await?;
    Ok(Json(json!({"ok":true})))
}

async fn unbind(access: Access, Path(id): Path<String>) -> Api<Json<Value>> {
    access
        .run_then(
            Directory,
            move |db, p| {
                db.unbind(&p.user, &id)?;
                Ok((p.user, id))
            },
            |s, (owner, id)| s.binding_changed(owner, id, "unbind"),
        )
        .await?;
    Ok(Json(json!({"ok":true})))
}

async fn vault(access: Access, Path(id): Path<String>) -> Api<Json<Value>> {
    access
        .run(Read, move |db, p| db.vault(&p.user, &id).map(Json))
        .await
}

async fn put_vault(
    access: Access,
    Path(id): Path<String>,
    Input(item): Input<VaultItem>,
) -> Api<Json<Value>> {
    let revision = access
        .run(Write, move |db, p| db.put_vault(&p.user, &id, item))
        .await?;
    Ok(Json(json!({"revision":revision})))
}

async fn delete_vault(access: Access, Path(id): Path<String>) -> Api<Json<Value>> {
    access
        .run(Write, move |db, p| db.delete_vault(&p.user, &id))
        .await?;
    Ok(Json(json!({"ok":true})))
}
