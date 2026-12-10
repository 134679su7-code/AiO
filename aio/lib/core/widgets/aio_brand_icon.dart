import 'package:material_ui/material_ui.dart';

/// Crisp vector renderer of AiO's brand icon (`brand-denodo.svg`) in Apple Blue (#0A84FF).
class AioBrandIcon extends StatelessWidget {
  final double size;
  final Color? color;

  const AioBrandIcon({
    super.key,
    this.size = 28,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    final c = color ?? const Color(0xFF0A84FF);
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(painter: _BrandDenodoPainter(c)),
    );
  }
}

class _BrandDenodoPainter extends CustomPainter {
  final Color color;
  const _BrandDenodoPainter(this.color);

  static const _polygons = <List<List<double>>>[
    [[11.0, 11.0], [13.0, 11.0], [13.0, 13.0], [11.0, 13.0]],
    [[3.634, 15.634], [5.366, 14.634], [6.366, 16.366], [4.634, 17.366]],
    [[11.0, 19.0], [13.0, 19.0], [13.0, 21.0], [11.0, 21.0]],
    [[18.634, 14.634], [20.366, 15.634], [19.366, 17.366], [17.634, 16.366]],
    [[17.634, 7.634], [19.366, 6.634], [20.366, 8.366], [18.634, 9.366]],
    [[11.0, 3.0], [13.0, 3.0], [13.0, 5.0], [11.0, 5.0]],
    [[3.634, 8.366], [4.634, 6.634], [6.366, 7.634], [5.366, 9.366]],
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.shortestSide / 24.0;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.05 * scale
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;

    for (final poly in _polygons) {
      final path = Path()
        ..moveTo(poly[0][0] * scale, poly[0][1] * scale)
        ..lineTo(poly[1][0] * scale, poly[1][1] * scale)
        ..lineTo(poly[2][0] * scale, poly[2][1] * scale)
        ..lineTo(poly[3][0] * scale, poly[3][1] * scale)
        ..close();
      canvas.drawPath(path, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _BrandDenodoPainter oldDelegate) =>
      oldDelegate.color != color;
}
