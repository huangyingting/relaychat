#![no_main]
use libfuzzer_sys::fuzz_target;
use relaychat_nostr::mesh::MeshSubsystem;

fuzz_target!(|data: &[u8]| {
    let mesh = MeshSubsystem::new();
    let _ = mesh.push_gatt_frame(1, data);
});
