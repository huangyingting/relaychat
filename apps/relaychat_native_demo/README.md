# RelayChat native demo

Independent Linux frontend: Flutter + our UI/domain/Dart bridge + Rust NIP-17.
No 0xchat, Tor, wallet, WebRTC or upstream plugins are dependencies of this app.
Bootstrap remains available at the repository root.

**Memory-only test identity/history. Closing the session loses the key.
Not production; no persistence, backup, MLS, BLE, media or calls yet.**

From the repository root:

```sh
cargo build --manifest-path native/relaychat_nostr/Cargo.toml --locked --lib --example local_relay
NATIVE_LIBRARY="$PWD/native/relaychat_nostr/target/debug/librelaychat_nostr.so"
cd apps/relaychat_native_demo
flutter pub get
flutter run -d linux --dart-define=RELAYCHAT_NATIVE_LIBRARY="$NATIVE_LIBRARY"
```

Use your chosen relay URLs, or the localhost test relay described in the
[implementation record](../../docs/implementation/nip17-p0.zh-CN.md).
Development identifiers are `dev.relaychat.relaychat_native_demo`, not release IDs.
