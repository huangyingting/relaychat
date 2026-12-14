#![no_main]
use libfuzzer_sys::fuzz_target;
use relaychat_nostr::bitchat_wire::{
    BitchatAnnouncement, BitchatFragmentFrame, BitchatNoisePayload, BitchatPrivateMessage,
    BitchatWirePacket,
};

fuzz_target!(|data: &[u8]| {
    let _ = BitchatWirePacket::decode(data);
    let _ = BitchatAnnouncement::decode_tlv(data);
    let _ = BitchatPrivateMessage::decode_tlv(data);
    let _ = BitchatNoisePayload::decode(data);
    let _ = BitchatFragmentFrame::decode(data);
});
