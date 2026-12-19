use super::Phase;
use nexdesk_directory::ToHost;
use nexdesk_files::{FileError, FileReply};
use nexdesk_session::{
    collaboration::{Capabilities, Problem, Reply},
    control::{Action, ControlMessage},
};
use serde_json::{Value, from_value, json};

fn samples() -> Value {
    serde_json::from_str(include_str!("../../../../tools/contracts/protocol.json")).unwrap()
}

#[test]
fn shared_grants_and_control_packets() {
    let fixture = samples();
    for grant in fixture["grants"].as_array().unwrap() {
        let parsed = from_value::<Capabilities>(grant["bits"].clone());
        assert_eq!(
            parsed.ok().map(Capabilities::is_file_request),
            grant["files"].as_bool()
        );
    }
    for raw in fixture["input"].as_array().unwrap() {
        let action: Action = from_value(raw.clone()).unwrap();
        assert_eq!(json!(action), *raw);
        let packet = ControlMessage::Action(action);
        assert_eq!(ControlMessage::unpack(&packet.clone().pack()), Some(packet));
    }
    let mut action: Action = from_value(fixture["input"][0].clone()).unwrap();
    action.x += 1;
    assert!(ControlMessage::unpack(&ControlMessage::Action(action.clone()).pack()).is_none());
    action.x = 0;
    action.kind = 999;
    assert!(ControlMessage::unpack(&ControlMessage::Action(action).pack()).is_none());
}

#[test]
fn shared_replies_and_terminal_phases() {
    let fixture = samples();
    for reply in fixture["registrations"].as_array().unwrap() {
        assert_eq!(json!(from_value::<ToHost>(reply.clone()).unwrap()), *reply);
    }
    assert!(from_value::<ToHost>(json!({"type":"unknown"})).is_err());
    assert!(from_value::<ToHost>(json!({"type":"registered"})).is_err());
    for sample in fixture["responses"].as_array().unwrap() {
        let raw = sample["reply"].clone();
        if sample["request"] == "clipboard_read" {
            from_value::<Result<Reply, Problem>>(raw).unwrap().unwrap();
        } else {
            let reply = from_value::<Result<FileReply, FileError>>(raw.clone()).unwrap();
            assert_eq!(json!(reply), raw);
        }
    }
    for phase in [
        Phase::Queued,
        Phase::Scanning,
        Phase::Transferring,
        Phase::Paused,
        Phase::Reconnecting,
        Phase::Complete,
        Phase::Skipped,
        Phase::Failed,
        Phase::Canceled,
    ] {
        let key = if phase.terminal() {
            "terminal"
        } else {
            "active"
        };
        assert!(fixture[key].as_array().unwrap().contains(&json!(phase)));
    }
}
