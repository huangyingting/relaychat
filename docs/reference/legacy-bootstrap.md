# Legacy Bootstrap Boundary & Clean-Room Research Reference

> **Status**: **Reference / Archive** — Preserves the historical `0xchat` bootstrap isolation boundary, upstream license notices, and clean-room Mosavi static research workflow.  
> **Back to Hub**: [Documentation Hub](../README.md)

---

## 1. Legacy `0xchat` Bootstrap Isolation

This repository originally bootstrapped from [0xchat](https://github.com/0xchat-app/0xchat-app-main).
The independent RelayChat stack (`apps/relaychat`, `packages/relaychat_core`, `packages/relaychat_native`, `packages/relaychat_ui`, `native/relaychat_nostr`, and `services/relaychatd`) has **zero runtime dependency** on `0xchat`.

The legacy upstream shell remains isolated in root `lib/` and upstream packages (`packages/0xchat-core`, `packages/base_framework`, `packages/business_modules`, `packages/nostr-dart`, `packages/cashu-dart`):

- Only `lib/relaychat/infrastructure/oxchat_gateway.dart` imports upstream messaging code.
- Root-level native identifiers, icons, Firebase configuration, and legacy release workflows belong to the upstream bootstrap — **do not publish mobile releases from the root directory**; use `apps/relaychat` (`io.relaychat.app`) instead.

### Running the Legacy Bootstrap Shell (Historical Reference)

```sh
# Legacy shell over upstream 0xchat engine (requires Flutter 3.38.10)
flutter pub get
flutter run --dart-define=RELAYCHAT_SHELL=true

# In-memory UI preview (no encryption or network)
flutter run -d chrome --target lib/relaychat_preview.dart
```

---

## 2. Clean-Room Mosavi Static Research

Initial product scoping included clean-room static inspection of the published Mosavi Android package without bypassing authentication or intercepting runtime traffic:

- **Detailed Android Technical Dossier**: [`docs/mosavi-reverse-engineering.md`](../mosavi-reverse-engineering.md)
- **Early Nostr Architecture Draft**: [`docs/architecture.zh-CN.md`](../architecture.zh-CN.md)
- **Sanitized Static Reports**: `research/mosavi-1.9.4.json` and `research/upstream.json` (no Mosavi APK, source code, artwork, or credential values are committed).

To reproduce the sanitized static APK report locally:

```sh
python3 -m venv .venv
.venv/bin/pip install -r tools/requirements-apk.txt
curl -fL https://download.mosavi.io/original_apk/mosavi_1.9.4.apk -o /tmp/mosavi-1.9.4.apk
.venv/bin/python tools/apk_inspector.py /tmp/mosavi-1.9.4.apk --output /tmp/mosavi-report.json
```

---

## 3. License Boundary Notes

- `packages/relaychat_core` and our original RelayChat modules are MIT-licensed.
- Preserve upstream notices in the isolated legacy directories: upstream application/UI files are MIT, while `packages/0xchat-core` (`chatcore`) and certain upstream protocol components are LGPL-3.0. Always review dependency and distribution obligations before distributing artifacts built from legacy directories.
