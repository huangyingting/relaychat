#![no_main]
use libfuzzer_sys::fuzz_target;
use relaychat_nostr::media::{extract_wav_metadata, strip_image_metadata};

fuzz_target!(|data: &[u8]| {
    let _ = strip_image_metadata("image/jpeg", data);
    let _ = strip_image_metadata("image/png", data);
    let _ = extract_wav_metadata(data);
});
