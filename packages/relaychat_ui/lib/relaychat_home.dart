import 'dart:async';

import 'package:flutter/material.dart';
import 'package:relaychat_core/relaychat_core.dart';

class RelayChatHome extends StatefulWidget {
  const RelayChatHome({
    super.key,
    required this.gateway,
    this.onOpenBootstrap,
    this.preview = false,
    this.notice,
    this.onCloseSession,
  });

  final MessagingGateway gateway;
  final VoidCallback? onOpenBootstrap;
  final bool preview;
  final String? notice;
  final VoidCallback? onCloseSession;

  @override
  State<RelayChatHome> createState() => _RelayChatHomeState();
}

class _RelayChatHomeState extends State<RelayChatHome> {
  List<Contact> _contacts = [];
  String? _identity;
  String? _error;
  Timer? _timer;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    _refresh();
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _refresh());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_loading) return;
    _loading = true;
    final identity = widget.gateway.currentPublicKey;
    try {
      final contacts =
          identity == null ? <Contact>[] : await widget.gateway.loadContacts();
      if (!mounted || widget.gateway.currentPublicKey != identity) return;
      setState(() {
        _identity = identity;
        _contacts = contacts;
        _error = null;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _identity = identity;
          _contacts = [];
          _error = 'Could not load contacts. Try refreshing.';
        });
      }
    } finally {
      _loading = false;
    }
  }

  void _open(String recipient) {
    try {
      final service = ConversationService(widget.gateway, recipient);
      Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) =>
            _ConversationPage(service: service, notice: widget.notice),
      ));
    } on MessagingException catch (error) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(error.toString())));
    }
  }

  Future<void> _newChat() async {
    final controller = TextEditingController();
    final peer = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('New direct chat'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'npub or public key'),
          onSubmitted: (value) => Navigator.pop(context, value),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(context, controller.text),
              child: const Text('Open')),
        ],
      ),
    );
    // Let the dialog's reverse transition finish before disposing its field.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    controller.dispose();
    if (mounted && peer != null) _open(peer);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: const Text('RelayChat'),
          actions: [
            if (widget.onCloseSession != null)
              IconButton(
                tooltip: 'End demo session',
                onPressed: widget.onCloseSession,
                icon: const Icon(Icons.logout),
              ),
            IconButton(
              tooltip: 'Refresh',
              onPressed: _refresh,
              icon: const Icon(Icons.refresh),
            ),
            if (widget.onOpenBootstrap != null)
              IconButton(
                tooltip: 'Open 0xchat bootstrap',
                onPressed: widget.onOpenBootstrap,
                icon: const Icon(Icons.launch),
              ),
          ],
        ),
        floatingActionButton: _identity == null
            ? null
            : FloatingActionButton(
                onPressed: _newChat, child: const Icon(Icons.edit_outlined)),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: Column(
              children: [
                if (widget.preview || widget.notice != null)
                  MaterialBanner(
                    content: Text(widget.notice ??
                        'Offline UI preview. Messages stay in memory; no encryption '
                            'or network delivery is performed.'),
                    actions: const [SizedBox.shrink()],
                  ),
                if (_error != null)
                  Padding(
                      padding: const EdgeInsets.all(16), child: Text(_error!)),
                if (_identity == null)
                  Expanded(
                    child: Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.forum_outlined, size: 64),
                          const SizedBox(height: 16),
                          const Text('Your identity. Your conversations.'),
                          const SizedBox(height: 16),
                          if (widget.onOpenBootstrap != null)
                            FilledButton(
                              onPressed: widget.onOpenBootstrap,
                              child: const Text('Create or import an identity'),
                            ),
                        ],
                      ),
                    ),
                  )
                else ...[
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: SelectableText('Your public key: $_identity'),
                  ),
                  Expanded(
                    child: _contacts.isEmpty
                        ? const Center(
                            child:
                                Text('Start a direct chat using a public key.'))
                        : ListView.builder(
                            itemCount: _contacts.length,
                            itemBuilder: (context, index) {
                              final contact = _contacts[index];
                              return ListTile(
                                leading: const CircleAvatar(
                                    child: Icon(Icons.person)),
                                title: Text(contact.name),
                                subtitle: Text(contact.publicKey,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis),
                                onTap: () => _open(contact.publicKey),
                              );
                            },
                          ),
                  ),
                ],
              ],
            ),
          ),
        ),
      );
}

class _ConversationPage extends StatefulWidget {
  const _ConversationPage({required this.service, this.notice});

  final ConversationService service;
  final String? notice;

  @override
  State<_ConversationPage> createState() => _ConversationPageState();
}

class _ConversationPageState extends State<_ConversationPage> {
  final _draft = TextEditingController();
  List<DirectMessage> _messages = [];
  String? _error;
  Timer? _timer;
  bool _refreshing = false;
  bool _sending = false;
  bool _sessionChanged = false;

  @override
  void initState() {
    super.initState();
    _refresh();
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _refresh());
  }

  @override
  void dispose() {
    _timer?.cancel();
    _draft.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_refreshing || _sessionChanged) return;
    _refreshing = true;
    try {
      final messages = await widget.service.history();
      if (mounted) setState(() => _messages = messages);
    } catch (error) {
      _showError(error);
    } finally {
      _refreshing = false;
    }
  }

  void _showError(Object error) {
    if (!mounted) return;
    setState(() {
      _error = error is MessagingException
          ? error.toString()
          : 'The operation could not be completed. Try again.';
      if (error is MessagingException &&
          error.failure == MessagingFailure.sessionChanged) {
        _sessionChanged = true;
        _messages = [];
      }
    });
  }

  Future<void> _send() async {
    if (_sending || _sessionChanged) return;
    final text = _draft.text;
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      await widget.service.send(text);
      if (!mounted) return;
      if (_draft.text == text) _draft.clear();
      await _refresh();
    } catch (error) {
      _showError(error);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Direct chat')),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: Column(
                children: [
                  if (widget.notice != null)
                    MaterialBanner(
                      content: Text(widget.notice!),
                      actions: const [SizedBox.shrink()],
                    ),
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(widget.service.peer,
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child:
                          Text(_error!, key: const Key('conversation-error')),
                    ),
                  Expanded(
                    child: ListView.builder(
                      reverse: true,
                      itemCount: _messages.length,
                      itemBuilder: (context, index) {
                        final message = _messages[_messages.length - 1 - index];
                        final outgoing =
                            message.sender == widget.service.identity;
                        return Align(
                          alignment: outgoing
                              ? Alignment.centerRight
                              : Alignment.centerLeft,
                          child: Card(
                            margin: const EdgeInsets.symmetric(
                                horizontal: 16, vertical: 4),
                            child: Padding(
                              padding: const EdgeInsets.all(12),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(message.text),
                                  if (outgoing)
                                    Text(
                                      switch (message.delivery) {
                                        DeliveryState.pending =>
                                          'Awaiting relay confirmation',
                                        DeliveryState.relayAccepted =>
                                          'Accepted by relay',
                                        DeliveryState.failed => 'Not accepted',
                                        DeliveryState.unknown =>
                                          'Confirmation unknown; may still arrive',
                                      },
                                      style: Theme.of(context)
                                          .textTheme
                                          .labelSmall,
                                    ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Row(
                      children: [
                        Expanded(
                          child: TextField(
                            key: const Key('message-draft'),
                            controller: _draft,
                            enabled: !_sessionChanged,
                            minLines: 1,
                            maxLines: 4,
                            decoration:
                                const InputDecoration(labelText: 'Message'),
                          ),
                        ),
                        IconButton(
                          tooltip: 'Send',
                          onPressed: _sending || _sessionChanged ? null : _send,
                          icon: Icon(_sending
                              ? Icons.hourglass_empty
                              : Icons.send_outlined),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
}
