import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr/qr.dart';

import 'package:aio/core/widgets/aio_toast.dart';

class QrScannerBridge {
  static const _channel = MethodChannel('com.aio.media.aio/qr_scanner');

  static bool get isSupported => Platform.isAndroid;

  static Future<String?> scan() async {
    if (!isSupported) return null;
    return _channel.invokeMethod<String>('scanQr');
  }
}

class QrCodePairingDialog extends StatelessWidget {
  final String pairingUri;

  const QrCodePairingDialog({super.key, required this.pairingUri});

  static Future<void> show(BuildContext context, String pairingUri) {
    return showDialog<void>(
      context: context,
      builder: (_) => QrCodePairingDialog(pairingUri: pairingUri),
    );
  }

  @override
  Widget build(BuildContext context) {
    final qrCode = QrCode.fromData(
      data: pairingUri,
      errorCorrectLevel: QrErrorCorrectLevel.M,
    );
    final qrImage = QrImage(qrCode);

    return AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      title: const Row(
        children: [
          Icon(Icons.qr_code_2_rounded, color: Color(0xFF0A84FF), size: 22),
          SizedBox(width: 10),
          Text('配对码', style: TextStyle(fontSize: 18)),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(16),
            ),
            child: SizedBox(
              width: 210,
              height: 210,
              child: CustomPaint(
                painter: _QrCodePainter(qrImage),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            '用其他设备扫码或粘贴配对码',
            style: TextStyle(
              fontSize: 12.5,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
        FilledButton.icon(
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: pairingUri));
            if (context.mounted) {
              AioToast.show(
                context,
                '已复制配对码',
                tone: AioToastTone.success,
              );
              Navigator.pop(context);
            }
          },
          icon: const Icon(Icons.copy_rounded, size: 17),
          label: const Text('复制'),
        ),
      ],
    );
  }
}

class _QrCodePainter extends CustomPainter {
  final QrImage qrImage;

  _QrCodePainter(this.qrImage);

  @override
  void paint(Canvas canvas, Size size) {
    final count = qrImage.moduleCount;
    if (count <= 0) return;
    final cell = size.width / count;
    final paint = Paint()
      ..color = const Color(0xFF111216)
      ..style = PaintingStyle.fill;

    for (int r = 0; r < count; r++) {
      for (int c = 0; c < count; c++) {
        if (qrImage.isDark(r, c)) {
          canvas.drawRect(
            Rect.fromLTWH(c * cell, r * cell, cell + 0.3, cell + 0.3),
            paint,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _QrCodePainter oldDelegate) =>
      oldDelegate.qrImage != qrImage;
}
