# RelayChat

Our own messenger, bootstrapped from [0xchat](https://github.com/0xchat-app/0xchat-app-main).
The original application remains available while we replace it incrementally.
This is an initial development baseline, **not a Mosavi-compatible or production-ready app**.

## Our application boundary

`packages/relaychat_core` contains our MIT-licensed messaging contracts and
conversation rules, with no dependency on 0xchat, Flutter, storage or cryptography.
`packages/relaychat_ui` owns our inbox and text-only direct-chat interface;
`lib/relaychat/presentation` keeps compatibility exports for the bootstrap.
Only `lib/relaychat/infrastructure/oxchat_gateway.dart` imports the upstream
messaging implementation. Replace that adapter, rather than importing upstream
models into our interface, when our own backend is ready.

The adapter calls upstream's private-message API and preserves its callback handlers;
its actual deployed wire path has not been independently verified.
A relay acknowledgement means **accepted by a relay**, not delivered or read.
Timed-out publishes may still arrive; the interface preserves the draft and
does not retry automatically.

### Run our shell over the 0xchat engine

Requires Flutter `3.38.10`.

```sh
flutter pub get
flutter run --dart-define=RELAYCHAT_SHELL=true
```

Create/import an identity using the bootstrap button, then return to our shell
or restart the app. Contacts and message history use the upstream account database
and relay connections. Onboarding, groups, attachments, calls and settings remain
in the bootstrap. Accounts with an app passcode use upstream's unlock flow and
upstream home until our own lock-screen integration is implemented.

Without the define, the original 0xchat launch flow is unchanged.
Native package identifiers, icons, Firebase configuration and release workflows
are still upstream's: **do not publish mobile releases under this configuration**.
The new shell has not been validated with two devices or against Mosavi.

### Offline interface preview

```sh
flutter run -d chrome --target lib/relaychat_preview.dart
flutter build web --target lib/relaychat_preview.dart --no-wasm-dry-run
```

The preview explicitly uses an in-memory adapter. It performs no encryption,
relay communication or real delivery. It is not the production browser client.

### Our native NIP-17 implementation (Linux P0)

`native/relaychat_nostr` now owns standard NIP-17 encryption, recipient kind-10050
relay discovery, NIP-42 authentication, self copies, deduplication and relay-OK
tracking. `packages/relaychat_native` connects our existing Flutter interface to
it through a C JSON ABI, off the UI thread. Neither package imports 0xchat.
`apps/relaychat_native_demo` packages this frontend independently: it uses only
Flutter and our own UI/domain/bridge packages, without upstream Tor, wallet or
WebRTC plugins. The root native entry remains a bootstrap compatibility wrapper.
The [implementation record](docs/implementation/nip17-p0.zh-CN.md) describes the
actual API, data, behavior, interoperability fixtures and remaining work.

**Test identities and history are memory-only. Closing the session loses the
key. No import, backup, persistence, MLS, BLE, attachments or calls yet.
Do not use important identities or conversations.**

Requires stable Rust, Flutter `3.38.10` and standard Flutter Linux build tools
(Clang/LLVM/LLD, CMake, Ninja, pkg-config and GTK3 development packages).

```sh
cargo build --manifest-path native/relaychat_nostr/Cargo.toml --locked --lib --example local_relay
NATIVE_LIBRARY="$PWD/native/relaychat_nostr/target/debug/librelaychat_nostr.so"
cd apps/relaychat_native_demo
flutter pub get
flutter run -d linux --dart-define=RELAYCHAT_NATIVE_LIBRARY="$NATIVE_LIBRARY"
```

Enter your chosen relay URLs and create an ephemeral identity. Open two instances
using the same discovery relay, copy each displayed public key into the other's
new-chat dialog, and exchange text. The optional private inbox relay list is
published separately; the peer must publish kind 10050. No NIP-04 fallback.
For local-only development, run this in another terminal at the repository root
and use its printed URL:

```sh
native/relaychat_nostr/target/debug/examples/local_relay
```

This localhost relay is a fault-injection **test fixture, not a production relay**.
For a release-mode development bundle, run from the repository root:

```sh
(cd apps/relaychat_native_demo && flutter pub get && flutter build linux)
cp native/relaychat_nostr/target/debug/librelaychat_nostr.so apps/relaychat_native_demo/build/linux/x64/release/bundle/lib/
apps/relaychat_native_demo/build/linux/x64/release/bundle/relaychat_native_demo
```

The entry finds the bundled library, then falls back to the source-tree debug
library when launched from the repository root. Override with
`--dart-define=RELAYCHAT_NATIVE_LIBRARY=/absolute/path/to/library.so` for nested
development runs. Mobile packaging and real-device tests remain outstanding.
The standalone app has its own development identifier; bootstrap identifiers,
icons and release configuration remain unchanged. Neither is a production release.

### Focused checks

```sh
(cd packages/relaychat_core && dart pub get && dart test && dart analyze)
flutter test test/relaychat_home_test.dart test/relaychat_gateway_test.dart
flutter analyze lib/relaychat lib/relaychat_preview.dart test/relaychat_home_test.dart test/relaychat_gateway_test.dart
python3 -m unittest discover -s tools/tests
```

Native and cross-language checks (build the library/example first):

```sh
cargo test --manifest-path native/relaychat_nostr/Cargo.toml --locked
cargo fmt --manifest-path native/relaychat_nostr/Cargo.toml --check
cargo clippy --manifest-path native/relaychat_nostr/Cargo.toml --all-targets --locked -- -D warnings
(cd packages/relaychat_native && dart pub get && dart test && dart analyze)
flutter test test/relaychat_native_interop_test.dart
(cd apps/relaychat_native_demo && flutter pub get && flutter test && flutter analyze)
```

## Mosavi artifact research

最新实施方案请阅读[完整自有产品设计包](docs/design/README.zh-CN.md)：
Nostr 在线主协议、Marmot/MLS 群、原生 BLE 离线平面，以及 API、数据、技术栈和 UI。
这些是设计与契约，不表示当前 0xchat 原型已完成 MDK/mesh/通话集成。
新增原生 NIP-17 P0 实现与设计范围的区别见上述实施记录。

团队架构设计请先阅读[中文研究总结与架构设计](docs/architecture.zh-CN.md)。

The detailed [Android technical dossier](docs/mosavi-reverse-engineering.md)
documents recovered protocols, group keys, encrypted transport, media format,
calls, storage, and implementation decisions. This is comprehensive static
research, not complete runtime/server/native recovery.
The JSON inventories include 154 application API contracts, 10 third-party
contracts, 703 model schemas, deployment origins with secrets removed, and
native-library metadata.

`research/mosavi-1.9.4.json` is a sanitized, reproducible static APK report.
`research/upstream.json` records the upstream commit, license boundaries,
replacement sequence and known release blockers. No Mosavi APK, source,
artwork or credential values are committed.

```sh
python3 -m venv .venv
.venv/bin/pip install -r tools/requirements-apk.txt
curl -fL https://download.mosavi.io/original_apk/mosavi_1.9.4.apk -o /tmp/mosavi-1.9.4.apk
.venv/bin/python tools/apk_inspector.py /tmp/mosavi-1.9.4.apk --output /tmp/mosavi-report.json
```

The inspected APK identifies a native Android implementation and packages
Stream Video, Firebase Messaging, WCDB/MMKV, secp256k1 and libsodium. Its
identifiers include NIP-04, NIP-44 v2, gift wrapping, group administration,
message recall and disappearing messages. These are static indicators,
not proof of active behavior, encryption guarantees or wire compatibility.
In particular, Nostr identity compatibility does not establish compatible
private groups or call signaling. No server authentication was bypassed and
no runtime traffic was intercepted.

The new domain package is MIT-licensed. Preserve upstream notices: the
application/UI is MIT, while `chatcore` and some protocol components are
LGPL-3.0. Review all dependencies and distribution obligations before release;
isolating an adapter does not remove those obligations.

## Upstream 0xchat documentation

A secure, open-source chat app built on the [Nostr](https://nostr.com) protocol.

Available on **Android · iOS · macOS · Linux · Windows**.

## Reliable Hosting

Since Nostr servers are heavily spammed, for reliable media hosting we recommend self-hosting your own media distributor using [Originless](https://github.com/besoeasy/Originless) and adding it as your own server in 0xchat.

## Project Layout

0xchat is a single repository. Every package it builds on lives under
`packages/` and is wired up as a local path dependency, so a plain `git clone`
gives you the whole tree — there are no submodules to initialise:

| Path | Contents |
| --- | --- |
| `packages/0xchat-core` | Nostr client core (`chatcore`) |
| `packages/nostr-dart` | Nostr protocol library (`nostr_core_dart`) |
| `packages/cashu-dart` | Cashu ecash library (`cashu_dart`) |
| `packages/base_framework/*` | Shared infrastructure: common, theme, network, cache manager, localizable, module service, push |
| `packages/business_modules/*` | Features: home, login, chat, chat UI, usercenter, discovery, calling, wallet |

A change spanning several of these is a single pull request.

## Getting Started

Requires Flutter `3.38.10`.

**1. Install dependencies**

```sh
flutter pub get
```

(`sh ox_pub_get.sh` still works and does the same thing.)

**2. iOS / macOS — install CocoaPods dependencies**

```sh
(cd ios && pod install)   # iOS
(cd macos && pod install) # macOS
```

**3. Build**

```sh
flutter build apk       # Android
flutter build ios       # iOS
flutter build macos     # macOS
flutter build linux     # Linux
flutter build windows   # Windows
```

**4. Windows — build the installer**

`flutter build windows` leaves a loose folder under `build/`. To produce the
same `setup.exe` that CI attaches to releases, compile the
[Inno Setup](https://jrsoftware.org/isinfo.php) script afterwards:

```sh
"C:\Program Files (x86)\Inno Setup 6\ISCC.exe" windows\packaging\oxchat.iss
```

The installer is written to `dist/`. It installs per-user by default (no admin
prompt, with an all-users option on the first page), creates a Start Menu
shortcut and an optional desktop shortcut, and registers an uninstaller.

**Build and test with Docker (Linux only)**

Use the included Dockerfile to build and test in a clean container without
installing Flutter or system build dependencies on your machine.

```sh
docker build -t oxchat-linux-builder . && docker run --rm -v "$PWD":/workspace -v /tmp/oxchat-pub-cache:/root/.pub-cache oxchat-linux-builder && ./build/linux/x64/release/bundle/oxchat_app_main
```

