import 'package:flutter/material.dart';

import '../theme/nd_theme.dart';

enum NdFileKind {
  drive,
  folder,
  desktop,
  downloads,
  documents,
  pictures,
  videos,
  music,
  home,
  archive,
  image,
  pdf,
  document,
  code,
  application,
  file;

  static NdFileKind forFile(String name) {
    final dot = name.lastIndexOf('.');
    if (dot <= 0) return file;
    return switch (name.substring(dot + 1).toLowerCase()) {
      'zip' || 'rar' || '7z' || 'tar' || 'gz' || 'xz' => archive,
      'png' || 'jpg' || 'jpeg' || 'webp' || 'gif' || 'svg' || 'bmp' => image,
      'pdf' => pdf,
      'doc' ||
      'docx' ||
      'xls' ||
      'xlsx' ||
      'ppt' ||
      'pptx' ||
      'md' ||
      'txt' ||
      'log' ||
      'tag' ||
      'ini' => document,
      'dart' ||
      'rs' ||
      'js' ||
      'ts' ||
      'json' ||
      'yaml' ||
      'yml' ||
      'toml' ||
      'xml' ||
      'py' ||
      'go' ||
      'cpp' ||
      'h' => code,
      'exe' || 'msi' || 'dmg' || 'pkg' || 'appimage' || 'deb' => application,
      _ => file,
    };
  }
}

class NdFileIcon extends StatelessWidget {
  const NdFileIcon(this.kind, {super.key, this.size = NdSpace.xl});

  final NdFileKind kind;
  final double size;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: size,
    child: CustomPaint(painter: _FileIconPainter(kind, context.nd)),
  );
}

class _FileIconPainter extends CustomPainter {
  const _FileIconPainter(this.kind, this.palette);

  final NdFileKind kind;
  final NexDeskPalette palette;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 24, size.height / 24);
    switch (kind) {
      case NdFileKind.drive:
        _drive(canvas);
      case NdFileKind.desktop:
        _desktop(canvas);
      case NdFileKind.folder ||
          NdFileKind.downloads ||
          NdFileKind.documents ||
          NdFileKind.pictures ||
          NdFileKind.videos ||
          NdFileKind.music ||
          NdFileKind.home:
        _folder(canvas);
      case NdFileKind.archive:
        _archive(canvas);
      default:
        _paper(canvas);
    }
    canvas.restore();
  }

  void _drive(Canvas canvas) {
    final (body, face) = palette.fileDrive;
    canvas.drawPath(
      Path()
        ..moveTo(3, 14)
        ..lineTo(6, 6)
        ..quadraticBezierTo(6.5, 4, 8.5, 4)
        ..lineTo(15.5, 4)
        ..quadraticBezierTo(17.5, 4, 18, 6)
        ..lineTo(21, 14)
        ..close(),
      Paint()..color = body,
    );
    _rounded(canvas, const Rect.fromLTRB(3, 13, 21, 20), 2, face);
    canvas.drawCircle(
      const Offset(17, 16.5),
      1,
      Paint()..color = palette.filePaper.$1,
    );
  }

  void _desktop(Canvas canvas) {
    final frame = palette.fileApplication;
    final screen = Color.lerp(frame, palette.filePaper.$1, .58)!;
    _rounded(canvas, const Rect.fromLTRB(2.5, 3.5, 21.5, 16.5), 2, frame);
    _rounded(canvas, const Rect.fromLTRB(5, 6, 19, 13.5), 1, screen);
    _rounded(canvas, const Rect.fromLTRB(10.5, 15.5, 13.5, 19.5), 1, frame);
    _rounded(canvas, const Rect.fromLTRB(7.5, 18, 16.5, 20.5), 1, frame);
  }

  void _folder(Canvas canvas) {
    final tint = switch (kind) {
      NdFileKind.downloads => Color.lerp(
        palette.fileImage,
        palette.fileCode,
        .28,
      ),
      NdFileKind.documents => palette.fileCode,
      NdFileKind.pictures => palette.fileImage,
      NdFileKind.videos => Color.lerp(palette.fileCode, palette.filePdf, .40),
      NdFileKind.music => palette.filePdf,
      NdFileKind.home => palette.fileApplication,
      _ => null,
    };
    final (back, front) = tint == null
        ? palette.fileFolder
        : (tint, Color.lerp(tint, palette.filePaper.$1, .45)!);
    canvas.drawPath(
      Path()
        ..moveTo(2, 7)
        ..quadraticBezierTo(2, 4.5, 4.5, 4.5)
        ..lineTo(8.5, 4.5)
        ..quadraticBezierTo(9.5, 4.5, 10.5, 5.5)
        ..lineTo(12, 7)
        ..lineTo(19, 7)
        ..quadraticBezierTo(22, 7, 22, 9.5)
        ..lineTo(22, 18)
        ..lineTo(2, 18)
        ..close(),
      Paint()..color = back,
    );
    _rounded(canvas, const Rect.fromLTRB(2, 9, 22, 20.5), 2.5, front);
    if (tint != null) {
      final ink = palette.isDark ? palette.bgShell : palette.textSecondary;
      _mark(canvas, const Offset(12, 14.5), ink);
    }
  }

  void _archive(Canvas canvas) {
    final (body, zip) = palette.fileArchive;
    _rounded(canvas, const Rect.fromLTRB(4, 3, 20, 21), 2.5, body);
    _rounded(canvas, const Rect.fromLTRB(10.5, 3, 13.5, 17), 1, zip);
    for (final y in [5.5, 8.5, 11.5]) {
      _rounded(canvas, Rect.fromLTWH(11, y, 2, 1), .5, body);
    }
    _rounded(canvas, const Rect.fromLTRB(10, 15, 14, 18.5), 1, zip);
  }

  void _paper(Canvas canvas) {
    final (paper, fold) = palette.filePaper;
    canvas.drawPath(
      Path()
        ..moveTo(6.5, 2)
        ..lineTo(13, 2)
        ..lineTo(20, 9)
        ..lineTo(20, 19.5)
        ..quadraticBezierTo(20, 22, 17.5, 22)
        ..lineTo(6.5, 22)
        ..quadraticBezierTo(4, 22, 4, 19.5)
        ..lineTo(4, 4.5)
        ..quadraticBezierTo(4, 2, 6.5, 2)
        ..close(),
      Paint()..color = paper,
    );
    canvas.drawPath(
      Path()
        ..moveTo(13, 2)
        ..lineTo(13, 7)
        ..quadraticBezierTo(13, 9, 15, 9)
        ..lineTo(20, 9)
        ..close(),
      Paint()..color = fold,
    );

    final badge = switch (kind) {
      NdFileKind.code => palette.fileCode,
      NdFileKind.image => palette.fileImage,
      NdFileKind.pdf => palette.filePdf,
      NdFileKind.application => palette.fileApplication,
      _ => null,
    };
    if (badge == null) {
      _lines(canvas, const Offset(12, 14.5), palette.fileLines);
    } else {
      _rounded(canvas, const Rect.fromLTRB(9, 11, 22, 21), 2, badge);
      _mark(canvas, const Offset(15.5, 16), palette.accentFg);
    }
  }

  void _mark(Canvas canvas, Offset center, Color color) {
    canvas.save();
    canvas.translate(center.dx, center.dy);
    final fill = Paint()..color = color;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..strokeWidth = 1.6;
    switch (kind) {
      case NdFileKind.code:
        canvas.drawPath(
          Path()
            ..moveTo(-1.7, -2.1)
            ..lineTo(-3.8, 0)
            ..lineTo(-1.7, 2.1)
            ..moveTo(1.7, -2.1)
            ..lineTo(3.8, 0)
            ..lineTo(1.7, 2.1),
          stroke,
        );
      case NdFileKind.image || NdFileKind.pictures:
        canvas.drawPath(
          Path()
            ..moveTo(-4, 2.5)
            ..lineTo(-1.4, -1.7)
            ..lineTo(.3, .6)
            ..lineTo(2.1, -2.2)
            ..lineTo(4.3, 2.5)
            ..close(),
          fill,
        );
      case NdFileKind.pdf:
        canvas.drawPath(
          Path()
            ..moveTo(-3.5, 2)
            ..quadraticBezierTo(-.5, .3, .1, -2.4)
            ..quadraticBezierTo(.8, .4, 3.5, 1)
            ..quadraticBezierTo(.3, .1, -3.5, 2),
          stroke,
        );
      case NdFileKind.application:
        _rounded(canvas, const Rect.fromLTRB(-3.5, -2.5, 3.5, 2.5), 1, color);
        canvas.drawLine(
          const Offset(-2.5, -.7),
          const Offset(2.5, -.7),
          stroke..color = palette.fileApplication,
        );
      case NdFileKind.downloads:
        canvas.drawPath(
          Path()
            ..moveTo(0, -2.6)
            ..lineTo(0, 2.4)
            ..moveTo(-2.2, .2)
            ..lineTo(0, 2.4)
            ..lineTo(2.2, .2),
          stroke,
        );
      case NdFileKind.documents:
        _lines(canvas, Offset.zero, color);
      case NdFileKind.videos:
        canvas.drawPath(
          Path()
            ..moveTo(-2, -3)
            ..lineTo(3, 0)
            ..lineTo(-2, 3)
            ..close(),
          fill,
        );
      case NdFileKind.music:
        canvas.drawCircle(const Offset(-1.5, 1.8), 1.4, fill);
        canvas.drawPath(
          Path()
            ..moveTo(-.2, 1.8)
            ..lineTo(-.2, -2.7)
            ..lineTo(2.6, -1.7),
          stroke,
        );
      case NdFileKind.home:
        canvas.drawPath(
          Path()
            ..moveTo(-3.5, -.5)
            ..lineTo(0, -3.3)
            ..lineTo(3.5, -.5)
            ..lineTo(2.5, -.5)
            ..lineTo(2.5, 2.7)
            ..lineTo(-2.5, 2.7)
            ..lineTo(-2.5, -.5)
            ..close(),
          fill,
        );
      default:
        break;
    }
    canvas.restore();
  }

  void _lines(Canvas canvas, Offset center, Color color) {
    _rounded(
      canvas,
      Rect.fromLTWH(center.dx - 4, center.dy - 1.8, 8, 1.6),
      .8,
      color,
    );
    _rounded(
      canvas,
      Rect.fromLTWH(center.dx - 4, center.dy + 1.7, 5.5, 1.6),
      .8,
      color,
    );
  }

  void _rounded(Canvas canvas, Rect bounds, double radius, Color color) {
    canvas.drawRRect(
      RRect.fromRectAndRadius(bounds, Radius.circular(radius)),
      Paint()..color = color,
    );
  }

  @override
  bool shouldRepaint(_FileIconPainter oldDelegate) =>
      kind != oldDelegate.kind || palette != oldDelegate.palette;
}
