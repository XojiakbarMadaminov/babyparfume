import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import '../data/products_repository.dart';
import 'product_form_dialog.dart';

Future<LocalProduct?> resolveScannedProduct(BuildContext context,
    {required ProductsRepository repository,
    required String storeId,
    required String barcode,
    required bool canCreate,
    VoidCallback? onCreated}) async {
  final code = barcode.trim();
  if (code.isEmpty) return null;
  final route = ModalRoute.of(context);
  final messenger = ScaffoldMessenger.of(context);
  void notice(String text) =>
      messenger.showSnackBar(SnackBar(content: Text(text)));
  LocalProduct? product;
  try {
    product = await repository.lookupScanned(storeId, code);
  } catch (error) {
    if (context.mounted && route?.isCurrent != false) {
      notice(error is DioException && error.response?.statusCode == 403
          ? 'Mahsulotni ko‘rish uchun ruxsat berilmagan.'
          : 'Mahsulotni tekshirib bo‘lmadi. Internetni tekshirib qayta urining.');
    }
    return null;
  }
  if (!context.mounted || route?.isCurrent == false) return null;
  if (product != null) return product;
  if (!canCreate || !RegExp(r'^\d{1,100}$').hasMatch(code)) {
    notice('Shtrix-kod bo‘yicha mahsulot topilmadi. $code');
    return null;
  }
  final create = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
              icon: const Icon(Icons.add_box_outlined),
              title: const Text('Mahsulot topilmadi'),
              content: Column(mainAxisSize: MainAxisSize.min, children: [
                Text(code, style: Theme.of(ctx).textTheme.titleMedium),
                const SizedBox(height: 12),
                const Text('Yangi tovar qo‘shishni xohlaysizmi?',
                    textAlign: TextAlign.center),
              ]),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('Bekor qilish')),
                FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: const Text('Yaratish')),
              ]));
  if (create != true || !context.mounted) return null;
  await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => ProductFormDialog(
          storeId: storeId,
          repository: repository,
          initialBarcode: code,
          onCreated: (value) => product = value));
  if (context.mounted && product != null) onCreated?.call();
  return product;
}
