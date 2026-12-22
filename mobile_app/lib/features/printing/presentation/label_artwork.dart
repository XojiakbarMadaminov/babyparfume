import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../../../core/utils/currency_format.dart';
import '../../products/data/products_repository.dart';
import '../data/label_barcode.dart';

class LabelArtwork extends CustomPainter {
  final LocalProduct product;
  final String store;
  final Map<String, dynamic> profile;
  final String modules;
  final int width;
  final int height;
  LabelArtwork(this.product, this.store, this.profile)
      : width = ((profile['width_mm'] as num) * 8).round(),
        height = ((profile['height_mm'] as num) * 8).round(),
        modules = LabelBarcode.modules(
            product.barcode ?? '', profile['layout']?['symbology'] ?? 'auto') {
    if (height > 2400 ||
        width > 2400 ||
        height - 2 * margin < 66 ||
        width - 2 * margin < modules.length) {
      throw const FormatException('Yorliq kichik. Kattaroq o‘lcham tanlang.');
    }
  }
  int get margin =>
      ((profile['layout']?['margin_mm'] as num? ?? 1) * 8).round();
  bool get price => profile['layout']?['show_price'] == true;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / width, size.height / height);
    canvas.drawColor(Colors.white, BlendMode.src);
    final available = width - 2 * margin;
    final h = height - 2 * margin;
    final ink = Paint()
      ..color = Colors.black
      ..isAntiAlias = false;
    void text(String value, double top, double bottom,
        {bool bold = false, bool shrink = false}) {
      double font = math.min((bottom - top) * h * .78, bold ? 45.0 : 27.0);
      final painter = TextPainter(
          textDirection: TextDirection.ltr, maxLines: 1, ellipsis: '…');
      while (true) {
        painter.text = TextSpan(
            text: value,
            style: TextStyle(
                color: Colors.black,
                height: 1,
                fontSize: font,
                fontWeight: bold ? FontWeight.w800 : FontWeight.w500));
        painter.layout(maxWidth: available.toDouble());
        if (!shrink || !painter.didExceedMaxLines || font <= 6) break;
        font -= 1;
      }
      painter.paint(
          canvas,
          Offset((width - painter.width) / 2,
              margin + ((top + bottom) * h - painter.height) / 2));
      painter.dispose();
    }

    final branded = price && height >= 200 && store.isNotEmpty;
    if (branded) text(store, 0, .14, bold: true);
    text(product.name, branded ? .14 : 0, price ? .33 : .44, bold: true);
    if (price) {
      text(CurrencyFormat.format(product.price), .33, .56,
          bold: true, shrink: true);
    }
    // Keep every narrow bar the same whole number of printer dots.
    final quiet = modules.length == 113 ? 18 : 20;
    final unit = math.min(
        width ~/ modules.length, available ~/ (modules.length - quiet));
    final left = (width - modules.length * unit) ~/ 2;
    for (int i = 0; i < modules.length; i++) {
      if (modules[i] == '1') {
        canvas.drawRect(
            Rect.fromLTRB(
                (left + i * unit).toDouble(),
                margin + h * (price ? .59 : .47),
                (left + (i + 1) * unit).toDouble(),
                margin + h * .84),
            ink);
      }
    }
    text(product.barcode!, .85, 1, shrink: true);
    canvas.restore();
  }

  Future<String> bitmap() async {
    final recorder = ui.PictureRecorder();
    paint(Canvas(recorder), Size(width.toDouble(), height.toDouble()));
    final picture = recorder.endRecording();
    final image = await picture.toImage(width, height);
    picture.dispose();
    try {
      final pixels =
          (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
      final stride = (width + 7) ~/ 8;
      final bytes = Uint8List(stride * height);
      for (int y = 0; y < height; y++) {
        for (int x = 0; x < width; x++) {
          if (pixels.getUint8((y * width + x) * 4) < 140) {
            bytes[y * stride + (x ~/ 8)] |= 128 >> (x % 8);
          }
        }
      }
      return base64Encode(bytes);
    } finally {
      image.dispose();
    }
  }

  @override
  bool shouldRepaint(LabelArtwork oldDelegate) =>
      product != oldDelegate.product ||
      store != oldDelegate.store ||
      profile != oldDelegate.profile;
}

class LabelSample extends StatelessWidget {
  final LocalProduct product;
  final String store;
  final Map<String, dynamic> profile;
  const LabelSample(this.product, this.store, this.profile, {super.key});
  @override
  Widget build(BuildContext context) {
    try {
      final artwork = LabelArtwork(product, store, profile);
      return Center(
          child: AspectRatio(
              aspectRatio: artwork.width / artwork.height,
              child: ClipRect(child: CustomPaint(painter: artwork))));
    } on FormatException catch (error) {
      return Center(child: Text(error.message, textAlign: TextAlign.center));
    }
  }
}
