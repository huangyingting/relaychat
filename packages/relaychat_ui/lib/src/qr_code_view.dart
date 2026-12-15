import 'dart:collection';

import 'package:material_ui/material_ui.dart';
import 'package:relaychat_core/relaychat_core.dart';

import 'store.dart';
import 'wechat_controls.dart';
import 'wechat_theme.dart';

/// Pure-Dart ISO/IEC 18004 QR Code widget rendered via [CustomPaint].
class QrCodeView extends StatelessWidget {
  const QrCodeView({
    super.key,
    required this.data,
    this.size = 200,
    this.quietZoneModules = 4,
    this.semanticLabel,
    this.isEnglish = false,
  });

  static final LinkedHashMap<String, QrCodeMatrix> _matrixCache =
      LinkedHashMap<String, QrCodeMatrix>();
  static const int _maxCachedMatrices = 32;

  static QrCodeMatrix? _cachedMatrixFor(String data) {
    if (data.isEmpty || data.length > 3500) return null;
    final hit = _matrixCache.remove(data);
    if (hit != null) {
      _matrixCache[data] = hit;
      return hit;
    }
    try {
      final created = QrCodeMatrix.fromString(data);
      _matrixCache[data] = created;
      while (_matrixCache.length > _maxCachedMatrices) {
        _matrixCache.remove(_matrixCache.keys.first);
      }
      return created;
    } catch (_) {
      return null;
    }
  }

  final String data;
  final double size;
  final int quietZoneModules;
  final String? semanticLabel;
  final bool isEnglish;

  @override
  Widget build(BuildContext context) {
    final effectiveSize = size < 48 ? 48.0 : size;
    final effectiveQuietZone = quietZoneModules.clamp(1, 8);
    final matrix = _cachedMatrixFor(data);

    final isEn = isEnglish;
    if (matrix == null) {
      return Container(
        width: effectiveSize,
        height: effectiveSize,
        alignment: Alignment.center,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Text(
          data.isEmpty
              ? (isEn ? 'No QR data available' : '暂无可生成的二维码数据')
              : (isEn
                    ? 'Payload exceeds single QR capacity; copy as text instead'
                    : '载荷超过单张 QR 容量，请复制文本传输'),
          textAlign: TextAlign.center,
        ),
      );
    }

    return Semantics(
      label:
          semanticLabel ??
          (isEn
              ? 'Security verification QR (${matrix.size}x${matrix.size})'
              : '安全核验二维码 (${matrix.size}x${matrix.size})'),
      image: true,
      child: Container(
        width: effectiveSize,
        height: effectiveSize,
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: const Color(0xFFFFFFFF),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: Theme.of(context).colorScheme.outlineVariant,
          ),
        ),
        child: RepaintBoundary(
          child: CustomPaint(
            key: const Key('rendered-qr-custom-paint'),
            size: Size.square(effectiveSize - 16),
            painter: _QrMatrixPainter(
              matrix: matrix,
              quietZone: effectiveQuietZone,
            ),
          ),
        ),
      ),
    );
  }
}

class _QrMatrixPainter extends CustomPainter {
  const _QrMatrixPainter({required this.matrix, required this.quietZone});

  final QrCodeMatrix matrix;
  final int quietZone;

  static final Paint _bgPaint = Paint()..color = const Color(0xFFFFFFFF);
  static final Paint _fgPaint = Paint()
    ..color = const Color(0xFF000000)
    ..style = PaintingStyle.fill;

  @override
  void paint(Canvas canvas, Size size) {
    final total = matrix.size + quietZone * 2;
    final cell = size.shortestSide / total;
    canvas.drawRect(Offset.zero & size, _bgPaint);

    // Batch all dark QR modules into a single Path draw call instead of up to
    // ~5,000 individual canvas.drawRect GPU commands per paint.
    final path = Path();
    for (var r = 0; r < matrix.size; r++) {
      final top = (r + quietZone) * cell;
      for (var c = 0; c < matrix.size; c++) {
        if (matrix.isDark(r, c)) {
          path.addRect(
            Rect.fromLTWH(
              (c + quietZone) * cell,
              top,
              cell + 0.35,
              cell + 0.35,
            ),
          );
        }
      }
    }
    canvas.drawPath(path, _fgPaint);
  }

  @override
  bool shouldRepaint(covariant _QrMatrixPainter oldDelegate) =>
      oldDelegate.matrix != matrix || oldDelegate.quietZone != quietZone;
}

/// Opens native camera QR scanner when available or allows pasting QR payload.
Future<String?> showQrScannerOrPasteDialog({
  required BuildContext context,
  required RelayChatStore store,
  required String title,
  String hintText = '粘贴扫描到的二维码载荷…',
}) async {
  final scanned = await store.mediaBridge.scanQrCode();
  if (scanned != null && scanned.trim().isNotEmpty) {
    return scanned.trim();
  }
  if (!context.mounted) return null;

  final value = await showDialog<String>(
    context: context,
    builder: (_) => _QrPasteDialog(
      title: title,
      hintText: hintText,
      isEnglish: store.strings.isEnglish,
    ),
  );
  if (value != null && value.trim().isNotEmpty) return value.trim();
  return null;
}

class _QrPasteDialog extends StatefulWidget {
  const _QrPasteDialog({
    required this.title,
    required this.hintText,
    this.isEnglish = false,
  });

  final String title;
  final String hintText;
  final bool isEnglish;

  @override
  State<_QrPasteDialog> createState() => _QrPasteDialogState();
}

class _QrPasteDialogState extends State<_QrPasteDialog> {
  final _textCtrl = TextEditingController();

  @override
  void dispose() {
    _textCtrl.clear();
    _textCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => WeChatDialog(
    title: widget.title,
    icon: Icons.qr_code_scanner_rounded,
    iconColor: WeChatColors.brandGreen,
    maxWidth: 440,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          widget.isEnglish
              ? 'Camera scanner unavailable; paste the QR payload directly:'
              : '未检测到系统扫码应用，可直接粘贴二维码数据：',
          style: TextStyle(
            fontSize: 13.5,
            color: WeChatColors.of(context).textSecondary,
            height: 1.45,
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _textCtrl,
          enableSuggestions: false,
          autocorrect: false,
          minLines: 2,
          maxLines: 5,
          decoration: InputDecoration(hintText: widget.hintText),
        ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: Text(widget.isEnglish ? 'Cancel' : '取消'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, _textCtrl.text.trim()),
        child: Text(widget.isEnglish ? 'Import' : '确认导入'),
      ),
    ],
  );
}
