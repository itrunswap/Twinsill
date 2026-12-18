//! Wire format shared by native and browser collaboration clients.

use nexdesk_core::CONTROL_PACKET_LIMIT;
use prost::Message;
use serde::{Serialize, de::DeserializeOwned};

const VERSION: u32 = 1;

#[derive(Message)]
struct Wire {
    #[prost(uint32, tag = "1")]
    version: u32,
    #[prost(uint64, tag = "2")]
    id: u64,
    #[prost(bytes, tag = "3")]
    message: Vec<u8>,
    #[prost(bytes, tag = "4")]
    data: Vec<u8>,
}

pub fn encode<T: Serialize>(id: u64, message: &T, data: Vec<u8>) -> Option<Vec<u8>> {
    encode_bounded(id, message, data, CONTROL_PACKET_LIMIT)
}

pub fn encode_native_file<T: Serialize>(id: u64, message: &T, data: Vec<u8>) -> Option<Vec<u8>> {
    encode_bounded(id, message, data, nexdesk_core::NATIVE_FILE_PACKET_LIMIT)
}

fn encode_bounded<T: Serialize>(
    id: u64,
    message: &T,
    data: Vec<u8>,
    limit: usize,
) -> Option<Vec<u8>> {
    if id == 0 {
        return None;
    }
    let packet = Wire {
        version: VERSION,
        id,
        message: serde_json::to_vec(message).ok()?,
        data,
    };
    (packet.encoded_len() <= limit).then(|| packet.encode_to_vec())
}

pub fn decode<T: DeserializeOwned>(packet: &[u8]) -> Option<(u64, T, Vec<u8>)> {
    let (id, message, data) = unpack(packet)?;
    Some((id, serde_json::from_slice(&message).ok()?, data))
}

/// Read the request ID before deserializing the operation-specific reply.
pub fn unpack(packet: &[u8]) -> Option<(u64, Vec<u8>, Vec<u8>)> {
    unpack_bounded(packet, CONTROL_PACKET_LIMIT)
}

pub fn unpack_native_file(packet: &[u8]) -> Option<(u64, Vec<u8>, Vec<u8>)> {
    unpack_bounded(packet, nexdesk_core::NATIVE_FILE_PACKET_LIMIT)
}

pub fn decode_native_file<T: DeserializeOwned>(packet: &[u8]) -> Option<(u64, T, Vec<u8>)> {
    let (id, message, data) = unpack_native_file(packet)?;
    Some((id, serde_json::from_slice(&message).ok()?, data))
}

fn unpack_bounded(packet: &[u8], limit: usize) -> Option<(u64, Vec<u8>, Vec<u8>)> {
    if !(1..=limit).contains(&packet.len()) {
        return None;
    }
    let packet = Wire::decode(packet).ok()?;
    if packet.version != VERSION || packet.id == 0 {
        return None;
    }
    Some((packet.id, packet.message, packet.data))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_native_file_records_can_carry_large_blocks() {
        let block = vec![3; nexdesk_core::NATIVE_FILE_BLOCK];
        assert!(encode(1, &true, block.clone()).is_none());
        let packet = encode_native_file(1, &true, block.clone()).unwrap();
        assert!(unpack(&packet).is_none());
        assert_eq!(decode_native_file::<bool>(&packet), Some((1, true, block)));
        assert!(
            encode_native_file(1, &true, vec![0; nexdesk_core::NATIVE_FILE_PACKET_LIMIT]).is_none()
        );
        assert!(encode(1, &true, vec![0; 12288]).is_some());
    }
}
