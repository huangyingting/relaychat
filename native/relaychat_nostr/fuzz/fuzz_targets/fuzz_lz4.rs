#![no_main]
use libfuzzer_sys::fuzz_target;
use relaychat_nostr::bitchat_wire::lz4_decompress_bitchat;

fuzz_target!(|data: &[u8]| {
    let _ = lz4_decompress_bitchat(data);
});
