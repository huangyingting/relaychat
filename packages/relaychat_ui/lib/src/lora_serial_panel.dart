import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'lora_serial.dart';
import 'store.dart';

class LoraSerialPanel extends StatefulWidget {
  const LoraSerialPanel({super.key, required this.store});

  final RelayChatStore store;

  @override
  State<LoraSerialPanel> createState() => _LoraSerialPanelState();
}

class _LoraSerialPanelState extends State<LoraSerialPanel> {
  final _path = TextEditingController(text: '/dev/ttyUSB0');
  final _key = TextEditingController();
  final _text = TextEditingController();
  bool _sideB = false;
  bool _busy = false;
  String _status = '';
  LoraSerialPort? _port;
  LoraSerialCodec? _codec;
  int _epoch = 0;
  (String, int)? _account;

  (String, int)? get _session {
    final a = widget.store.controller.activeAccount;
    return a == null || a.locked ? null : (a.accountId, a.sessionGeneration);
  }

  @override
  void initState() {
    super.initState();
    _account = _session;
    widget.store.controller.addListener(_checkAccount);
  }

  @override
  void didUpdateWidget(LoraSerialPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.store.controller != oldWidget.store.controller) {
      oldWidget.store.controller.removeListener(_checkAccount);
      widget.store.controller.addListener(_checkAccount);
      _reset();
    }
  }

  void _checkAccount() {
    if (_account != _session) setState(_reset);
  }

  void _reset() {
    _epoch++;
    _account = _session;
    _port?.close();
    _port = null;
    _codec = null;
    _busy = false;
    _status = '';
    _key.clear();
    _text.clear();
  }

  @override
  void dispose() {
    widget.store.controller.removeListener(_checkAccount);
    _reset();
    _path.dispose();
    _key.dispose();
    _text.dispose();
    super.dispose();
  }

  bool _current(int epoch) =>
      mounted && _epoch == epoch && _account != null && _account == _session;

  void _failed(int epoch, String message) {
    if (!_current(epoch)) return;
    setState(() {
      _reset();
      _status = message;
    });
  }

  Future<void> _connect() async {
    final epoch = ++_epoch;
    final t = widget.store.strings.t;
    setState(() => _busy = true);
    try {
      final env = Platform.environment;
      final root = env['XDG_STATE_HOME'] ?? '${env['HOME']}/.local/state';
      if (!root.startsWith('/')) throw StateError('No state directory');
      final codec = LoraSerialCodec(
        keyBase64: _key.text.trim(),
        sideB: _sideB,
        stateDirectory: Directory('$root/relaychat/lora'),
      );
      _key.clear();
      final port = await LoraSerialPort.open(_path.text.trim());
      if (!_current(epoch)) {
        port.close();
        return;
      }
      setState(() {
        _codec = codec;
        _port = port;
        _busy = false;
        _status = t('串口已打开；未确认对端', 'Serial open; peer not verified');
      });
      await for (final frame in codec.decode(port.read())) {
        if (!_current(epoch)) break;
        final message = await widget.store.controller.ingestLoraFrame(frame);
        if (!_current(epoch)) break;
        setState(() {
          _status = message == null
              ? t('消息未导入', 'Frame not imported')
              : t('收到已认证消息', 'Received authenticated message');
        });
      }
    } on FormatException {
      _failed(epoch, t('请检查密钥和串口路径', 'Check key and serial path'));
    } catch (_) {
      _failed(
        epoch,
        t(
          '连接失败：检查串口、权限和本地状态',
          'Disconnected: check serial device, permissions and local state',
        ),
      );
    }
  }

  Future<void> _send() async {
    final epoch = _epoch;
    final t = widget.store.strings.t;
    setState(() => _busy = true);
    try {
      final frame = await widget.store.controller.encodeLoraMessage(
        _text.text.trim(),
      );
      if (!_current(epoch)) return;
      if (frame == null) throw StateError('No frame');
      final data = await _codec!.encode(frame.frameBase64);
      if (!_current(epoch)) return;
      _port!.write(data);
      setState(() {
        _busy = false;
        _text.clear();
        _status = t(
          '已写入串口；未确认送达',
          'Serial write complete; delivery unconfirmed',
        );
      });
    } catch (_) {
      _failed(
        epoch,
        t('加密或写入失败，已断开', 'Encryption or write failed; disconnected'),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.store.strings.t;
    final size = utf8.encode(_text.text.trim()).length;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              t(
                '实验性 LoRa 透明串口 · 115200 8N1',
                'Experimental transparent LoRa serial · 115200 8N1',
              ),
            ),
            if (_port == null) ...[
              Text(
                t(
                  '两端分别选 A/B。每对设备使用独立的随机密钥，状态丢失后请更换密钥。',
                  'Choose opposite A/B sides. Use a unique random key per pair; rotate after state loss.',
                ),
              ),
              TextField(
                controller: _path,
                enabled: !_busy,
                decoration: InputDecoration(
                  labelText: t('串口', 'Serial device'),
                ),
              ),
              TextField(
                controller: _key,
                enabled: !_busy,
                obscureText: true,
                enableSuggestions: false,
                autocorrect: false,
                decoration: InputDecoration(
                  labelText: t('32 字节密钥（Base64）', '32-byte key (Base64)'),
                ),
              ),
              Wrap(
                children: [
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => setState(() => _sideB = !_sideB),
                    child: Text(
                      '${t('本端', 'Local side')}: ${_sideB ? 'B' : 'A'}',
                    ),
                  ),
                  FilledButton(
                    onPressed: _busy || _account == null ? null : _connect,
                    child: Text(t('打开串口', 'Open serial')),
                  ),
                ],
              ),
            ] else ...[
              TextField(
                controller: _text,
                enabled: !_busy,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  labelText:
                      '${t('短消息', 'Message')} ($size/${LoraSerialCodec.maxMessageBytes} B)',
                ),
              ),
              Wrap(
                children: [
                  FilledButton(
                    onPressed:
                        _busy ||
                            size == 0 ||
                            size > LoraSerialCodec.maxMessageBytes
                        ? null
                        : _send,
                    child: Text(t('加密发送', 'Send encrypted')),
                  ),
                  TextButton(
                    onPressed: () => setState(_reset),
                    child: Text(t('断开', 'Disconnect')),
                  ),
                ],
              ),
            ],
            if (_status.isNotEmpty) Text(_status),
          ],
        ),
      ),
    );
  }
}
