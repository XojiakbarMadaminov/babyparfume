import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:babyparfume_mobile/features/printing/presentation/price_labels_screen.dart';
import 'package:babyparfume_mobile/features/printing/presentation/label_artwork.dart';
import 'package:babyparfume_mobile/features/printing/data/label_barcode.dart';
import 'package:babyparfume_mobile/features/printing/data/local_label_connection.dart';
import 'package:babyparfume_mobile/features/products/data/products_repository.dart';
import 'product_screens_test.dart'
    show PreviewProductsRepository, sampleProduct;
import 'printing_test.dart' show ScreenPrinting, printOptions;

class _Scans extends PreviewProductsRepository {
  bool missing = true;
  bool offline = false;
  @override
  Future<LocalProduct?> lookupScanned(String storeId, String barcode) async {
    if (offline) throw StateError('Offline');
    return missing && saves == 0 ? null : product;
  }
}

class _Printing extends ScreenPrinting {
  @override
  Future<Map<String, dynamic>> labelOptions(String id) async {
    final options = printOptions();
    (options['profiles'] as List).first.addAll({
      'width_mm': 30,
      'height_mm': 20,
      'layout': {'show_price': true}
    });
    (options['profiles'] as List).insert(0, <String, Object>{
      ...(options['profiles'] as List).first as Map<String, Object>,
      'id': 'plain',
      'name': 'Narxsiz',
      'layout': {'show_price': false},
    });
    return options;
  }
}

void main() {
  test('only store network IPv4 destinations are accepted', () {
    for (final ip in ['192.168.3.1', '10.0.0.22', '172.31.0.10']) {
      expect(LocalLabelConnection.isPrivate(ip), isTrue);
    }
    for (final ip in [
      '0.0.0.0',
      '127.0.0.1',
      '172.32.0.1',
      'ftp://10.0.0.1',
      'example.org',
      '8.8.8.8'
    ]) {
      expect(LocalLabelConnection.isPrivate(ip), isFalse);
    }
  });

  test('barcode encoding preserves leading zeros, quiet zones and checksum',
      () {
    final ean = LabelBarcode.modules('0012345678905', 'auto');
    expect(ean.length, 113);
    expect(ean, startsWith('0000000000010100011010011001'));
    expect(ean, endsWith('10011101010000000'));
    expect(() => LabelBarcode.modules('0012345678900', 'EAN13'),
        throwsFormatException);
    expect(LabelBarcode.modules('0012345678900', 'auto'), isNot(ean));
    expect(LabelBarcode.modules('0012', 'C128'),
        isNot(LabelBarcode.modules('12', 'C128')));
    expect(LabelBarcode.modules('0012', 'C128').length, 77);
  });

  testWidgets(
      'unknown scan opens the product form with the original code and goes straight to quantity',
      (tester) async {
    tester.view.physicalSize = const Size(340, 710);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final products = _Scans();
    final printer = _Printing();
    await tester.pumpWidget(MaterialApp(
        home: PriceLabelsScreen(
            storeId: '1',
            products: products,
            printing: printer,
            canCreate: true)));
    Future<void> scan() async {
      await tester.enterText(find.byType(TextField).first, '0012345678905');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
    }

    await scan();
    await tester.tap(find.text('Bekor qilish'));
    await tester.pumpAndSettle();
    expect(products.saves, 0);
    await scan();
    await tester.tap(find.text('Yaratish'));
    await tester.pumpAndSettle();
    expect(find.text('0012345678905'), findsOneWidget);
    for (final entry in {
      'Mahsulot nomi': 'Atir 50 ml',
      'Kelish narxi': '30000',
      'Sotish narxi': '45000'
    }.entries) {
      final field = find.widgetWithText(TextFormField, entry.key);
      await tester.ensureVisible(field);
      await tester.enterText(field, entry.value);
    }
    await tester.tap(find.text('Saqlash'));
    await tester.pumpAndSettle();
    expect(products.savedPayload?['barcode'], '0012345678905');
    expect(find.text('Yorliqlar soni'), findsOneWidget);
    await tester.tap(find.text('5').last);
    await tester.tap(find.text('Qo‘shish'));
    await tester.pumpAndSettle();
    expect(find.text('Chop etish · 5 ta'), findsOneWidget);
    await scan();
    await tester.tap(find.text('3').last);
    await tester.tap(find.text('Saqlash'));
    await tester.pumpAndSettle();
    expect(products.saves, 1);
    await tester.tap(find.text('Chop etish · 3 ta'));
    await tester.pumpAndSettle();
    expect(find.text('Shablon'), findsOneWidget);
    expect(find.text('3'), findsOneWidget);
    expect(find.textContaining('narx chiqmaydi'), findsNothing);
    await tester.tap(find.text('Narxsiz'));
    await tester.pumpAndSettle();
    expect(find.textContaining('narx chiqmaydi'), findsOneWidget);
    await tester.tap(find.text('Barcode 30×20'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Chop etish'));
    await tester.pumpAndSettle();
    expect(printer.previewBody?['items'], [
      {'product_id': '11', 'copies': 3}
    ]);
    expect(printer.submissions, 1);
    expect(tester.takeException(), isNull);
    await tester.tap(find.byTooltip('Yopish'));
    await tester.pumpAndSettle();
    expect(find.text('Hozircha tovar yo‘q'), findsOneWidget);
  });

  for (final offline in [false, true]) {
    testWidgets(
        'missing product does not offer creation when ${offline ? 'offline' : 'unauthorized'}',
        (tester) async {
      final products = _Scans()..offline = offline;
      await tester.pumpWidget(MaterialApp(
          home: PriceLabelsScreen(
              storeId: '1', products: products, canCreate: offline)));
      await tester.enterText(find.byType(TextField), '0012345678905');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(find.text('Yaratish'), findsNothing);
      expect(find.textContaining(offline ? 'Internetni' : 'topilmadi'),
          findsOneWidget);
      expect(products.saves, 0);
    });
  }
  testWidgets('offline artwork yields one packed bitmap per product',
      (tester) async {
    final artwork = LabelArtwork(sampleProduct(), 'Oson POS', {
      'width_mm': 30,
      'height_mm': 20,
      'layout': {'show_price': true}
    });
    final bytes =
        await tester.runAsync(() async => base64Decode(await artwork.bitmap()));
    expect(bytes?.length, 4800);
    expect(bytes!.any((v) => v != 0), true);
    final row = bytes
        .sublist(110 * 30, 111 * 30)
        .map((b) => b.toRadixString(2).padLeft(8, '0'))
        .join();
    final bars = artwork.modules.split('').map((v) => v * 2).join();
    expect(row, '${'0' * 7}$bars${'0' * 7}');
  });
}
