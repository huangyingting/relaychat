# Personal State Sync on Paired Devices

> **Back to Hub**: [Documentation Hub](../README.md) · **Related**: [Local Vault Threat Model](local-vault-threat-model.md) · [Security Policy](../../SECURITY.md)

Personal sync is off by default. For devices using the same Nostr account,
exchange pairing bundles in **both directions** so each device has verified
the other's device key. The return bundle does not need account keys. Enable
personal sync on each device. Consent (`privacy.personal_sync`) is local;
it is neither a service preference nor part of pairing backfill.

New draft edits, stars and read positions in Nostr and Marmot conversations
use the self-addressed NIP-17 channel. Each verified, non-revoked device
gets a separate ChaCha20-Poly1305 envelope inside the gift wrap. The key is
derived using X25519 over the paired device keys and domain-separated HKDF.
Both device IDs are authenticated. The shared account key alone cannot
decrypt the inner envelope. This does not provide forward secrecy.

Devices match conversations by plane and external ID and stars by provider
event ID, not local database IDs. Each draft and each star has its own
last-write-wins clock (milliseconds, advanced past the last observed value;
device ID breaks ties). Clearing a draft and removing a star are writes.
Read positions only advance. Legacy account-only read updates are ignored.

Delivery is best effort while connected. This does not upload a snapshot
or replay offline edits on reconnect. Both sides must already have the
conversation; stars need a matching non-disappearing message. Changes larger
than 24 KiB encoded stay local. Revocation is local: revoke a lost device on
each remaining device. Revocation cannot recall earlier ciphertext or
invalidate a previously shared Nostr account key.
