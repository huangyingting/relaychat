//! Deterministic fuzz/property smoke suite exercising every high-risk external binary parser
//! (`bitchat_wire`, `lz4_decompress_bitchat`, `strip_image_metadata`, `extract_wav_metadata`,
//! and `MeshWireHeader::decode_with_payload`) against thousands of adversarial/corrupted inputs
//! to guarantee zero panics, zero OOMs, and zero slice out-of-bounds bugs on every CI run.

use relaychat_nostr::bitchat_wire::{
    BitchatAnnouncement, BitchatFragmentFrame, BitchatNoisePayload, BitchatPrivateMessage,
    BitchatWirePacket, lz4_decompress_bitchat,
};
use relaychat_nostr::media::{extract_wav_metadata, strip_image_metadata};
use relaychat_nostr::mesh::MeshSubsystem;

fn xorshift64(state: &mut u64) -> u64 {
    let mut x = *state;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    *state = x;
    x
}

#[test]
fn fuzz_all_untrusted_binary_parsers_never_panic() {
    let mut seed: u64 = 0x5EED_CAFE_1234_ABCD;
    let seeds: Vec<Vec<u8>> = vec![
        vec![],
        vec![0xFF, 0xD8, 0xFF, 0xE1, 0x00, 0x01],
        vec![
            0xFF, 0xD8, 0xFF, 0xE1, 0xFF, 0xFF, b'E', b'x', b'i', b'f', 0, 0,
        ],
        b"\x89PNG\r\n\x1a\n\xFF\xFF\xFF\xFFIHDR\x00\x00\x00\x00".to_vec(),
        b"RIFF\xFF\xFF\xFF\xFFWAVEfmt \x14\x00\x00\x00\x11\x00\x01\x00\x40\x1F\x00\x00".to_vec(),
        vec![0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00],
        b"RCM1\x01\x00\x00\x00\xFF\xFF\xFF\xFF".to_vec(),
    ];

    let mesh = MeshSubsystem::new();
    for input in &seeds {
        let _ = BitchatWirePacket::decode(input);
        let _ = BitchatAnnouncement::decode_tlv(input);
        let _ = BitchatPrivateMessage::decode_tlv(input);
        let _ = BitchatNoisePayload::decode(input);
        let _ = BitchatFragmentFrame::decode(input);
        let _ = lz4_decompress_bitchat(input);
        let _ = strip_image_metadata("image/jpeg", input);
        let _ = strip_image_metadata("image/png", input);
        let _ = extract_wav_metadata(input);
        let _ = mesh.push_gatt_frame(1, input);
    }

    for i in 0..2000usize {
        let len = (xorshift64(&mut seed) as usize) % 320;
        let mut buf = vec![0u8; len];
        for b in &mut buf {
            *b = (xorshift64(&mut seed) & 0xFF) as u8;
        }
        // Bias some inputs toward valid magic prefixes so deep parser branches are exercised
        match i % 5 {
            0 if buf.len() >= 2 => {
                buf[0] = 0xFF;
                buf[1] = 0xD8;
            }
            1 if buf.len() >= 8 => {
                buf[0..8].copy_from_slice(b"\x89PNG\r\n\x1a\n");
            }
            2 if buf.len() >= 12 => {
                buf[0..4].copy_from_slice(b"RIFF");
                buf[8..12].copy_from_slice(b"WAVE");
            }
            3 if buf.len() >= 4 => {
                buf[0..4].copy_from_slice(b"RCM1");
            }
            4 if buf.len() >= 2 => {
                buf[0] = 1; // BitChat v1 version byte
            }
            _ => {}
        }
        let _ = BitchatWirePacket::decode(&buf);
        let _ = BitchatAnnouncement::decode_tlv(&buf);
        let _ = BitchatPrivateMessage::decode_tlv(&buf);
        let _ = BitchatNoisePayload::decode(&buf);
        let _ = BitchatFragmentFrame::decode(&buf);
        let _ = lz4_decompress_bitchat(&buf);
        let _ = strip_image_metadata("image/jpeg", &buf);
        let _ = strip_image_metadata("image/png", &buf);
        let _ = extract_wav_metadata(&buf);
        let _ = mesh.push_gatt_frame(1, &buf);
    }
}
