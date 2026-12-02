// ignore_for_file: deprecated_member_use

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:relaychat_core/relaychat_core.dart';
import 'package:relaychat_native/relaychat_native.dart';

import 'relaychat_home.dart';

const _notice =
    'Native NIP-17 demo: identity and history are memory-only. '
    'Closing this session loses the key and conversations. '
    'No backup, MLS groups, BLE or calls yet.';

void runNativeDemo() => runApp(
  MaterialApp(
    title: 'RelayChat - native NIP-17 demo',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff176b59)),
      useMaterial3: true,
    ),
    home: const NativeRelayChat(),
  ),
);

class NativeRelayChat extends StatefulWidget {
  const NativeRelayChat({super.key});

  @override
  State<NativeRelayChat> createState() => _NativeRelayChatState();
}

class _NativeRelayChatState extends State<NativeRelayChat> {
  final _discovery = TextEditingController(
    text: const String.fromEnvironment('RELAYCHAT_RELAYS'),
  );
  final _inbox = TextEditingController();
  NativeNip17Gateway? _gateway;
  String? _error;
  bool _busy = false;

  List<String> _urls(String input) => input
      .split(RegExp(r'[\s,]+'))
      .where((value) => value.isNotEmpty)
      .toList();

  Future<void> _open() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (!Platform.isLinux) {
        throw const MessagingException(MessagingFailure.nativeUnavailable);
      }
      const isProduct = bool.fromEnvironment('dart.vm.product');
      const configuredLibrary = String.fromEnvironment(
        'RELAYCHAT_NATIVE_LIBRARY',
      );
      final runtimeLibrary =
          Platform.environment['RELAYCHAT_NATIVE_LIBRARY']?.trim() ?? '';
      final bundledLibrary =
          '${File(Platform.resolvedExecutable).parent.path}/lib/librelaychat_nostr.so';
      const releaseLibrary =
          'native/relaychat_nostr/target/release/librelaychat_nostr.so';
      final libraryPath = configuredLibrary.isNotEmpty
          ? configuredLibrary
          : runtimeLibrary.isNotEmpty
          ? runtimeLibrary
          : File(bundledLibrary).existsSync()
          ? bundledLibrary
          : (!isProduct && File(releaseLibrary).existsSync())
          ? releaseLibrary
          : !isProduct
          ? 'native/relaychat_nostr/target/debug/librelaychat_nostr.so'
          : bundledLibrary;
      final gateway = await NativeNip17Gateway.open(
        libraryPath: libraryPath,
        relays: _urls(_discovery.text),
        inboxRelays: _urls(_inbox.text),
      );
      if (!mounted) {
        await gateway.close();
        return;
      }
      setState(() => _gateway = gateway);
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is MessagingException
              ? error.toString()
              : 'Could not open the native demo session.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _close() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _gateway?.close();
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'The demo session was closed with an error.');
      }
    } finally {
      if (mounted) {
        setState(() {
          _gateway = null;
          _busy = false;
        });
      }
    }
  }

  @override
  void dispose() {
    _discovery.dispose();
    _inbox.dispose();
    unawaited(_gateway?.close().catchError((Object _) {}));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final gateway = _gateway;
    if (gateway != null) {
      return RelayChatHome(
        key: ValueKey(gateway.currentPublicKey),
        gateway: gateway,
        notice: _notice,
        onCloseSession: _close,
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('RelayChat - native NIP-17')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: ListView(
            padding: const EdgeInsets.all(24),
            children: [
              const Text(_notice),
              const SizedBox(height: 24),
              TextField(
                controller: _discovery,
                enabled: !_busy,
                minLines: 1,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: 'Discovery relays (1-3)',
                  hintText: 'wss://your-relay.example',
                  helperText: 'Separate URLs with spaces, commas or newlines.',
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _inbox,
                enabled: !_busy,
                minLines: 1,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: 'Private inbox relays (optional, 1-3)',
                  helperText:
                      'Inbox relay URLs are public in kind 10050. '
                      'Blank uses discovery; never include credentials. '
                      'Local tests may use ws://127.0.0.1:port/.',
                ),
              ),
              const SizedBox(height: 16),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 16),
                  child: Text(_error!),
                ),
              FilledButton(
                onPressed: _busy ? null : _open,
                child: Text(
                  _busy ? 'Connecting...' : 'Create ephemeral identity',
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
