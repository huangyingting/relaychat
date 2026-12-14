export 'src/engine_gateway.dart';
export 'src/models.dart';
export 'src/qr_matrix.dart';
export 'src/reactive_controller.dart';

enum MessagingFailure {
  sessionRequired,
  sessionChanged,
  accountLocked,
  invalidRequest,
  invalidRecipient,
  emptyMessage,
  relayRejected,
  deliveryUnknown,
  uploadCancelled,
  recipientNotReady,
  payloadTooLarge,
  invalidRelay,
  idempotencyConflict,
  permissionRequired,
  identityChanged,
  cryptoFailure,
  unsupportedCapability,
  nativeUnavailable,
  resourceLimit,
  protocolFailure,
}

class MessagingException implements Exception {
  const MessagingException(this.failure, [this.detail]);

  final MessagingFailure failure;
  final String? detail;

  @override
  String toString() =>
      detail ??
      switch (failure) {
        MessagingFailure.uploadCancelled =>
          'Upload stopped. Select the same file to resume.',
        MessagingFailure.sessionRequired =>
          'Create or import an identity first.',
        MessagingFailure.sessionChanged =>
          'Your identity changed. Return to the inbox before continuing.',
        MessagingFailure.accountLocked =>
          'The encrypted vault is locked. Unlock it with your PIN first.',
        MessagingFailure.invalidRequest =>
          'The request parameters were invalid or malformed.',
        MessagingFailure.invalidRecipient =>
          'Enter a valid npub or 64-character public key.',
        MessagingFailure.emptyMessage => 'Enter a message first.',
        MessagingFailure.relayRejected =>
          'The relay did not accept the message.',
        MessagingFailure.deliveryUnknown =>
          'Relay confirmation timed out. The message may still arrive; check '
              'history before sending it again.',
        MessagingFailure.recipientNotReady =>
          'No usable NIP-17 inbox relay list (kind 10050) was found for this peer.',
        MessagingFailure.payloadTooLarge =>
          'Message exceeds the maximum supported UTF-8 byte limit.',
        MessagingFailure.invalidRelay =>
          'Use wss:// relay URLs, or ws:// with a loopback IP for local testing.',
        MessagingFailure.idempotencyConflict =>
          'Client message ID already exists with different parameters.',
        MessagingFailure.permissionRequired =>
          'Explicit user audience confirmation is required before sharing across planes.',
        MessagingFailure.identityChanged =>
          'Peer cryptographic identity changed; re-verify QR before continuing.',
        MessagingFailure.cryptoFailure =>
          'Cryptographic verification or decryption failed.',
        MessagingFailure.unsupportedCapability =>
          'This transport plane does not support the requested capability.',
        MessagingFailure.nativeUnavailable =>
          'The native engine could not be loaded. Build it and check the library path.',
        MessagingFailure.resourceLimit =>
          'The native engine reached a safety resource limit.',
        MessagingFailure.protocolFailure =>
          'The native protocol operation failed.',
      };
}
