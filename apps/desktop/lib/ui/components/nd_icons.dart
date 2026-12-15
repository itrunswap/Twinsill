import 'dart:math' as math;

import 'package:flutter/material.dart';

enum NdGlyph {
  wall,
  columns,
  desktop,
  link,
  linkOff,
  transfer,
  settings,
  feedback,
  windows,
  laptop,
  terminal,
  search,
  add,
  lan,
  copy,
  paste,
  eye,
  eyeOff,
  refresh,
  sync,
  mouse,
  folder,
  folderPlus,
  home,
  hardDrive,
  edit,
  file,
  external,
  grid,
  list,
  fullscreen,
  fullscreenExit,
  fitScreen,
  adjustments,
  metrics,
  signal,
  pin,
  shield,
  more,
  audio,
  mute,
  keyboard,
  text,
  lock,
  key,
  palette,
  power,
  upload,
  download,
  uploadCloud,
  delete,
  sort,
  play,
  pause,
  back,
  up,
  check,
  success,
  alert,
  info,
  cancel,
  chevronDown,
  chevronRight,
  minimize,
  maximize,
  restore,
  close,
}

class NdIcon extends StatelessWidget {
  const NdIcon(
    this.glyph, {
    super.key,
    this.size,
    this.color,
    this.filled = false,
  });

  final NdGlyph glyph;
  final double? size;
  final Color? color;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final theme = IconTheme.of(context);
    return SizedBox.square(
      dimension: size ?? theme.size ?? 24,
      child: CustomPaint(
        painter: _GlyphPainter(
          glyph,
          color ?? theme.color ?? Theme.of(context).colorScheme.onSurface,
          filled,
        ),
      ),
    );
  }
}

class _GlyphPainter extends CustomPainter {
  const _GlyphPainter(this.glyph, this.color, this.filled);

  final NdGlyph glyph;
  final Color color;
  final bool filled;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    canvas.save();
    canvas.scale(size.width / 24, size.height / 24);
    final ink = Paint()..color = color;
    final pen = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.65 * math.max(1, 24 / size.shortestSide)
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    void line(double x, double y, double endX, double endY) =>
        canvas.drawLine(Offset(x, y), Offset(endX, endY), pen);
    RRect rounded(double x, double y, double w, double h, double radius) =>
        RRect.fromRectAndRadius(
          Rect.fromLTWH(x, y, w, h),
          Radius.circular(radius),
        );
    void box(double x, double y, double w, double h, double radius) =>
        canvas.drawRRect(rounded(x, y, w, h, radius), filled ? ink : pen);
    void path(List<Offset> points, {bool solid = false, bool closed = false}) {
      final shape = Path()..addPolygon(points, closed || solid);
      canvas.drawPath(shape, solid ? ink : pen);
    }

    switch (glyph) {
      case NdGlyph.grid:
        for (final x in [3.5, 13.5]) {
          for (final y in [3.5, 13.5]) {
            box(x, y, 7, 7, 1.5);
          }
        }
      case NdGlyph.list:
        for (final y in [5.5, 12.0, 18.5]) {
          canvas.drawCircle(Offset(4, y), 1.6, ink);
          line(9, y, 20.5, y);
        }
      case NdGlyph.wall:
        for (final x in [3.0, 13.0]) {
          for (final y in [3.0, 13.0]) {
            box(x, y, 8, 8, 1.5);
          }
        }
      case NdGlyph.columns:
        box(3, 4.5, 18, 15, 2);
        line(9, 5, 9, 19);
        line(15, 5, 15, 19);
      case NdGlyph.desktop:
        box(3, 4, 18, 13, 2);
        line(12, 17, 12, 20);
        line(8, 20, 16, 20);
      case NdGlyph.link || NdGlyph.linkOff:
        canvas.save();
        canvas.translate(12, 12);
        canvas.rotate(-math.pi / 4);
        box(-10, -3.5, 9, 7, 3.5);
        box(1, -3.5, 9, 7, 3.5);
        if (glyph == NdGlyph.link) line(-3, 0, 3, 0);
        canvas.restore();
        if (glyph == NdGlyph.linkOff) line(4, 4, 20, 20);
      case NdGlyph.transfer:
        if (filled) {
          path(const [
            Offset(3, 7),
            Offset(15, 7),
            Offset(15, 4),
            Offset(21, 8.5),
            Offset(15, 13),
            Offset(15, 10),
            Offset(3, 10),
          ], solid: true);
          path(const [
            Offset(21, 14),
            Offset(9, 14),
            Offset(9, 11),
            Offset(3, 15.5),
            Offset(9, 20),
            Offset(9, 17),
            Offset(21, 17),
          ], solid: true);
        } else {
          line(3, 8, 21, 8);
          path(const [Offset(17, 4), Offset(21, 8), Offset(17, 12)]);
          line(21, 16, 3, 16);
          path(const [Offset(7, 12), Offset(3, 16), Offset(7, 20)]);
        }
      case NdGlyph.settings:
        final points = List<Offset>.generate(32, (index) {
          final angle = index * math.pi / 16 - math.pi / 2;
          final radius = index % 4 == 0 || index % 4 == 3 ? 8.0 : 10.0;
          return Offset(
            12 + math.cos(angle) * radius,
            12 + math.sin(angle) * radius,
          );
        });
        final gear = Path()
          ..fillType = PathFillType.evenOdd
          ..addPolygon(points, true)
          ..addOval(Rect.fromCircle(center: const Offset(12, 12), radius: 3.2));
        canvas.drawPath(gear, filled ? ink : pen);
      case NdGlyph.feedback:
        final bubble = Path()
          ..moveTo(6, 4)
          ..lineTo(18, 4)
          ..quadraticBezierTo(21, 4, 21, 7)
          ..lineTo(21, 15)
          ..quadraticBezierTo(21, 18, 18, 18)
          ..lineTo(11, 18)
          ..lineTo(5, 21)
          ..lineTo(5, 18)
          ..quadraticBezierTo(3, 18, 3, 15)
          ..lineTo(3, 7)
          ..quadraticBezierTo(3, 4, 6, 4)
          ..close();
        if (filled) {
          bubble.fillType = PathFillType.evenOdd;
          bubble.addRRect(rounded(7, 8, 10, 1.5, .75));
          bubble.addRRect(rounded(7, 12, 7, 1.5, .75));
          canvas.drawPath(bubble, ink);
        } else {
          canvas.drawPath(bubble, pen);
          line(7, 9, 17, 9);
          line(7, 13, 14, 13);
        }
      case NdGlyph.windows:
        for (final x in [4.0, 12.6]) {
          for (final y in [4.0, 12.6]) {
            canvas.drawRRect(rounded(x, y, 7.4, 7.4, .75), ink);
          }
        }
      case NdGlyph.laptop:
        box(4.5, 4.5, 15, 12, 1.6);
        path(const [
          Offset(4.5, 16.5),
          Offset(2.5, 19.5),
          Offset(21.5, 19.5),
          Offset(19.5, 16.5),
        ]);
      case NdGlyph.terminal:
        box(3, 4.5, 18, 15, 2);
        path(const [Offset(7, 9), Offset(10, 12), Offset(7, 15)]);
        line(12.5, 15, 17, 15);
      case NdGlyph.search:
        canvas.drawCircle(const Offset(10, 10), 5.5, pen);
        line(14, 14, 20, 20);
      case NdGlyph.add:
        line(5, 12, 19, 12);
        line(12, 5, 12, 19);
      case NdGlyph.lan:
        box(9, 3, 6, 5, 1);
        box(3, 16, 6, 5, 1);
        box(15, 16, 6, 5, 1);
        line(12, 8, 12, 12);
        path(const [
          Offset(6, 16),
          Offset(6, 12),
          Offset(18, 12),
          Offset(18, 16),
        ]);
      case NdGlyph.copy:
        box(8, 8, 12, 12, 2);
        final back = Path()
          ..moveTo(16, 5)
          ..quadraticBezierTo(16, 3.5, 14, 3.5)
          ..lineTo(5.5, 3.5)
          ..quadraticBezierTo(3.5, 3.5, 3.5, 5.5)
          ..lineTo(3.5, 14)
          ..quadraticBezierTo(3.5, 16, 5, 16);
        canvas.drawPath(back, pen);
      case NdGlyph.paste:
        box(5, 5, 14, 16, 2);
        box(9, 3, 6, 4, 1);
      case NdGlyph.eye || NdGlyph.eyeOff:
        final eye = Path()
          ..moveTo(2.5, 12)
          ..quadraticBezierTo(12, -.5, 21.5, 12)
          ..quadraticBezierTo(12, 24.5, 2.5, 12)
          ..close();
        canvas.drawPath(eye, pen);
        canvas.drawCircle(const Offset(12, 12), 3, pen);
        if (glyph == NdGlyph.eyeOff) line(4, 4, 20, 20);
      case NdGlyph.refresh:
        canvas.drawArc(const Rect.fromLTWH(4, 4, 16, 16), -.7, -5, false, pen);
        path(const [Offset(14, 5), Offset(20, 6), Offset(20, 11)]);
      case NdGlyph.sync:
        path(const [Offset(4, 8), Offset(20, 8), Offset(16, 4)]);
        path(const [Offset(20, 16), Offset(4, 16), Offset(8, 20)]);
      case NdGlyph.mouse:
        box(6.5, 3, 11, 18, 5.5);
        line(12, 3.5, 12, 8.5);
      case NdGlyph.home:
        canvas.drawPath(
          Path()
            ..moveTo(3, 11)
            ..lineTo(12, 3)
            ..lineTo(21, 11)
            ..moveTo(5, 10)
            ..lineTo(5, 21)
            ..lineTo(10, 21)
            ..lineTo(10, 15)
            ..lineTo(14, 15)
            ..lineTo(14, 21)
            ..lineTo(19, 21)
            ..lineTo(19, 10),
          pen,
        );
      case NdGlyph.folder || NdGlyph.folderPlus:
        path(const [
          Offset(3, 6),
          Offset(9.5, 6),
          Offset(12, 8.5),
          Offset(21, 8.5),
          Offset(21, 19),
          Offset(3, 19),
        ], closed: true);
        if (glyph == NdGlyph.folderPlus) {
          line(9, 13.5, 15, 13.5);
          line(12, 10.5, 12, 16.5);
        }
      case NdGlyph.hardDrive:
        path(const [
          Offset(3, 13),
          Offset(6, 5),
          Offset(18, 5),
          Offset(21, 13),
        ]);
        box(3, 13, 18, 6, 1.5);
        canvas.drawCircle(const Offset(7, 16), 1, ink);
        line(11, 16, 17, 16);
      case NdGlyph.edit:
        path(const [
          Offset(4, 20),
          Offset(5, 15.5),
          Offset(16.5, 4),
          Offset(20, 7.5),
          Offset(8.5, 19),
          Offset(4, 20),
        ], closed: true);
        line(14, 6.5, 17.5, 10);
      case NdGlyph.file:
        path(const [
          Offset(6, 3),
          Offset(14, 3),
          Offset(18, 7),
          Offset(18, 21),
          Offset(6, 21),
        ], closed: true);
        path(const [Offset(14, 3), Offset(14, 8), Offset(18, 8)]);
        line(9, 12, 15, 12);
        line(9, 16, 15, 16);
      case NdGlyph.external:
        path(const [
          Offset(12, 5),
          Offset(5, 5),
          Offset(5, 19),
          Offset(19, 19),
          Offset(19, 12),
        ]);
        path(const [Offset(14, 4), Offset(20, 4), Offset(20, 10)]);
        line(20, 4, 11, 13);
      case NdGlyph.fullscreen || NdGlyph.fullscreenExit:
        canvas.translate(12, 12);
        for (var corner = 0; corner < 4; corner++) {
          path(
            glyph == NdGlyph.fullscreen
                ? const [Offset(-3, -8), Offset(-8, -8), Offset(-8, -3)]
                : const [Offset(-8, -3), Offset(-3, -3), Offset(-3, -8)],
          );
          canvas.rotate(math.pi / 2);
        }
      case NdGlyph.fitScreen:
        box(3, 4, 18, 16, 2);
        path(const [Offset(8, 11), Offset(8, 8), Offset(11, 8)]);
        path(const [Offset(13, 16), Offset(16, 16), Offset(16, 13)]);
      case NdGlyph.adjustments:
        line(4, 6, 8, 6);
        line(12, 6, 20, 6);
        line(10, 4, 10, 8);
        line(4, 12, 14, 12);
        line(18, 12, 20, 12);
        line(16, 10, 16, 14);
        line(4, 18, 7, 18);
        line(11, 18, 20, 18);
        line(9, 16, 9, 20);
      case NdGlyph.metrics:
        box(3, 4, 18, 13, 2);
        path(const [
          Offset(5.5, 11),
          Offset(8, 11),
          Offset(10, 8),
          Offset(13, 13.5),
          Offset(15, 10),
          Offset(18.5, 10),
        ]);
        line(12, 17, 12, 20);
        line(8, 20, 16, 20);
      case NdGlyph.signal:
        line(5, 19, 5, 16);
        line(10, 19, 10, 12);
        line(15, 19, 15, 8);
        line(20, 19, 20, 4);
      case NdGlyph.pin:
        final head = Path()
          ..moveTo(8, 4)
          ..lineTo(16, 4)
          ..lineTo(15, 9)
          ..lineTo(18, 13)
          ..lineTo(18, 15)
          ..lineTo(6, 15)
          ..lineTo(6, 13)
          ..lineTo(9, 9)
          ..close();
        canvas.drawPath(head, filled ? ink : pen);
        line(12, 15, 12, 21);
      case NdGlyph.shield:
        final shield = Path()
          ..moveTo(12, 3)
          ..lineTo(20, 6)
          ..lineTo(20, 11)
          ..quadraticBezierTo(20, 17, 12, 21)
          ..quadraticBezierTo(4, 17, 4, 11)
          ..lineTo(4, 6)
          ..close();
        canvas.drawPath(shield, filled ? ink : pen);
      case NdGlyph.more:
        for (final x in [5.5, 12.0, 18.5]) {
          canvas.drawCircle(Offset(x, 12), 1.55, ink);
        }
      case NdGlyph.audio || NdGlyph.mute:
        path(const [
          Offset(3, 9),
          Offset(7, 9),
          Offset(12, 5),
          Offset(12, 19),
          Offset(7, 15),
          Offset(3, 15),
        ], closed: true);
        if (glyph == NdGlyph.audio) {
          canvas.drawArc(
            const Rect.fromLTWH(10, 7, 9, 10),
            -.75,
            1.5,
            false,
            pen,
          );
          canvas.drawArc(
            const Rect.fromLTWH(8, 4, 15, 16),
            -.75,
            1.5,
            false,
            pen,
          );
        } else {
          line(16, 9, 21, 14);
          line(21, 9, 16, 14);
        }
      case NdGlyph.keyboard:
        box(3, 5.5, 18, 13, 2);
        for (final x in [7.0, 12.0, 17.0]) {
          canvas.drawCircle(Offset(x, 10), 1.1, ink);
        }
        line(8, 14.5, 16, 14.5);
      case NdGlyph.text:
        line(4, 6, 20, 6);
        line(4, 12, 20, 12);
        line(4, 18, 14, 18);
      case NdGlyph.lock:
        canvas.drawArc(
          const Rect.fromLTWH(8, 3, 8, 10),
          math.pi,
          math.pi,
          false,
          pen,
        );
        line(8, 8, 8, 10);
        line(16, 8, 16, 10);
        box(5, 10, 14, 10, 2);
        line(12, 14, 12, 16);
      case NdGlyph.key:
        canvas.drawCircle(const Offset(8, 8), 4, pen);
        path(const [Offset(11, 11), Offset(20, 20), Offset(20, 16)]);
        line(16.5, 16.5, 19, 14);
      case NdGlyph.palette:
        final palette = Path()
          ..moveTo(12, 3)
          ..cubicTo(6, 3, 3, 7, 3, 12)
          ..cubicTo(3, 17, 7, 21, 12, 21)
          ..cubicTo(15, 21, 16, 19, 14.5, 17)
          ..cubicTo(13, 14.5, 16, 14, 18, 14)
          ..quadraticBezierTo(21, 14, 21, 11)
          ..cubicTo(21, 6, 17, 3, 12, 3)
          ..close();
        canvas.drawPath(palette, pen);
        for (final point in const [
          Offset(7.5, 11),
          Offset(10.5, 7.5),
          Offset(15.5, 7.5),
        ]) {
          canvas.drawCircle(point, 1.1, ink);
        }
      case NdGlyph.power:
        line(12, 3.5, 12, 11.5);
        canvas.drawArc(
          const Rect.fromLTWH(4, 4.5, 16, 16),
          -math.pi / 3,
          math.pi * 5 / 3,
          false,
          pen,
        );
      case NdGlyph.upload || NdGlyph.download || NdGlyph.up:
        final down = glyph == NdGlyph.download;
        final top = glyph == NdGlyph.up ? 5.0 : 4.0;
        final bottom = glyph == NdGlyph.up ? 20.0 : 15.5;
        final tip = down ? bottom : top;
        final arm = tip + (down ? -4.5 : 4.5);
        line(12, top, 12, bottom);
        path([Offset(7.5, arm), Offset(12, tip), Offset(16.5, arm)]);
        if (glyph != NdGlyph.up) line(5, 20, 19, 20);
      case NdGlyph.uploadCloud:
        final cloud = Path()
          ..moveTo(6.5, 18.5)
          ..cubicTo(.5, 18.5, 1, 9.5, 7, 10)
          ..cubicTo(7.5, 4, 17, 3, 18.5, 10.5)
          ..cubicTo(24, 11, 22.5, 18.5, 17.5, 18.5);
        canvas.drawPath(cloud, pen);
        line(12, 12, 12, 21);
        path(const [Offset(9, 15), Offset(12, 12), Offset(15, 15)]);
      case NdGlyph.delete:
        line(4, 7, 20, 7);
        path(const [Offset(9, 7), Offset(9, 4), Offset(15, 4), Offset(15, 7)]);
        path(const [
          Offset(6, 7),
          Offset(7, 20),
          Offset(17, 20),
          Offset(18, 7),
        ]);
      case NdGlyph.sort:
        line(4, 6, 20, 6);
        line(4, 12, 15, 12);
        line(4, 18, 10, 18);
      case NdGlyph.play:
        path(
          const [Offset(8, 5), Offset(19, 12), Offset(8, 19)],
          solid: filled,
          closed: true,
        );
      case NdGlyph.pause:
        line(8, 5, 8, 19);
        line(16, 5, 16, 19);
      case NdGlyph.back:
        path(const [Offset(11, 6), Offset(5, 12), Offset(11, 18)]);
        line(5, 12, 20, 12);
      case NdGlyph.check:
        path(const [Offset(4, 12), Offset(9.25, 17), Offset(20, 7)]);
      case NdGlyph.info || NdGlyph.alert || NdGlyph.success || NdGlyph.cancel:
        canvas.drawCircle(const Offset(12, 12), 8.5, pen);
        switch (glyph) {
          case NdGlyph.info:
            canvas.drawCircle(const Offset(12, 8), 1.15, ink);
            line(12, 12, 12, 16.5);
          case NdGlyph.alert:
            line(12, 7.5, 12, 12.5);
            canvas.drawCircle(const Offset(12, 16.5), 1.15, ink);
          case NdGlyph.success:
            path(const [Offset(8, 12), Offset(11, 15), Offset(16, 9.5)]);
          case NdGlyph.cancel:
            line(9, 9, 15, 15);
            line(15, 9, 9, 15);
          default:
            break;
        }
      case NdGlyph.chevronDown:
        path(const [Offset(6, 9), Offset(12, 15), Offset(18, 9)]);
      case NdGlyph.chevronRight:
        path(const [Offset(9, 6), Offset(15, 12), Offset(9, 18)]);
      case NdGlyph.minimize:
        line(6, 12, 18, 12);
      case NdGlyph.maximize:
        box(6, 6, 12, 12, 1);
      case NdGlyph.restore:
        box(5, 9, 10, 10, 1);
        path(const [
          Offset(9, 6),
          Offset(9, 5),
          Offset(19, 5),
          Offset(19, 15),
          Offset(18, 15),
        ]);
      case NdGlyph.close:
        line(6.5, 6.5, 17.5, 17.5);
        line(17.5, 6.5, 6.5, 17.5);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _GlyphPainter oldDelegate) =>
      oldDelegate.glyph != glyph ||
      oldDelegate.color != color ||
      oldDelegate.filled != filled;
}
