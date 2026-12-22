import 'dart:async';
import 'package:flutter/material.dart';
import '../../../core/sync/outbox_manager.dart';
import '../../../core/utils/currency_format.dart';
import '../../products/data/products_repository.dart';
import '../../products/presentation/barcode_scanner_sheet.dart';
import '../../products/presentation/scanned_product.dart';
import '../data/printing_repository.dart';
import 'print_dialog.dart';

class PriceLabelsScreen extends StatefulWidget {
  final String storeId;
  final bool canCreate;
  final int revision;
  final ProductsRepository? products;
  final PrintingRepository? printing;
  final VoidCallback? onCreated;
  const PriceLabelsScreen(
      {super.key,
      required this.storeId,
      this.canCreate = false,
      this.products,
      this.printing,
      this.revision = 0,
      this.onCreated});

  @override
  State<PriceLabelsScreen> createState() => _PriceLabelsScreenState();
}

class _PriceLabelsScreenState extends State<PriceLabelsScreen> {
  late final _repo =
      widget.products ?? ProductsRepository(outboxManager: OutboxManager());
  final _search = TextEditingController();
  final _selected = <String, LocalProduct>{};
  final _counts = <String, int>{};
  List<LocalProduct> _matches = [];
  Timer? _debounce;
  int _sequence = 0;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _search.dispose();
    _debounce?.cancel();
    super.dispose();
  }

  @override
  void didUpdateWidget(PriceLabelsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.revision != widget.revision && _search.text.isNotEmpty) {
      _query(_search.text);
    }
  }

  void _query(String text) {
    final request = ++_sequence;
    _debounce?.cancel();
    setState(() {
      _matches = [];
      _error = null;
    });
    if (text.trim().isEmpty) return;
    _debounce = Timer(const Duration(milliseconds: 200), () async {
      try {
        final data = await _repo.searchProducts(widget.storeId, query: text);
        if (!mounted || request != _sequence) return;
        setState(() {
          _matches = data.take(60).toList();
          if (data.isEmpty) _error = 'Mahsulot topilmadi.';
        });
      } catch (_) {
        if (mounted && request == _sequence) {
          setState(() => _error = 'Qidiruvni takrorlang.');
        }
      }
    });
  }

  void _clearSearch() {
    _search.clear();
    _query('');
    FocusManager.instance.primaryFocus?.unfocus();
  }

  Future<void> _scan() async {
    if (_busy) return;
    _clearSearch();
    String? code;
    await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        backgroundColor: Colors.transparent,
        builder: (_) =>
            BarcodeScannerSheet(onBarcodeScanned: (value) => code = value));
    if (mounted && code != null) await _resolve(code!);
  }

  Future<void> _resolve(String barcode) async {
    if (_busy) return;
    _clearSearch();
    setState(() => _busy = true);
    try {
      final product = await resolveScannedProduct(context,
          repository: _repo,
          storeId: widget.storeId,
          barcode: barcode,
          canCreate: widget.canCreate,
          onCreated: widget.onCreated);
      if (mounted && product != null) await _edit(product);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _edit(LocalProduct item) async {
    _clearSearch();
    if ((item.barcode ?? '').trim().isEmpty) {
      setState(() => _error = 'Mahsulotga avval shtrix-kod kiriting.');
      return;
    }
    final existing = _counts[item.id];
    final remaining =
        1000 - _counts.values.fold<int>(0, (a, b) => a + b) + (existing ?? 0);
    if ((existing == null && _selected.length >= 100) || remaining <= 0) {
      setState(() => _error =
          'Bitta topshiriqda 100 xil mahsulot va 1 000 tagacha yorliq bo‘lishi mumkin.');
      return;
    }
    final count = await showModalBottomSheet<int>(
        context: context,
        useSafeArea: true,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (_) =>
            _LabelQuantity(product: item, initial: existing, max: remaining));
    if (!mounted || count == null) return;
    setState(() {
      _selected[item.id] = item;
      _counts[item.id] = count;
    });
  }

  Future<void> _print() async {
    if (_busy || _selected.isEmpty) return;
    _clearSearch();
    setState(() => _busy = true);
    try {
      final rows = await Future.wait(
          _selected.keys.map((id) => _repo.getProduct(widget.storeId, id)));
      if (!mounted) return;
      final changed = rows.any((p) =>
          p == null ||
          p.price != _selected[p.id]?.price ||
          p.barcode != _selected[p.id]?.barcode ||
          p.name != _selected[p.id]?.name);
      if (changed) {
        setState(() {
          _selected.clear();
          for (final p in rows.whereType<LocalProduct>()) {
            _selected[p.id] = p;
          }
          _counts.removeWhere((id, _) => !_selected.containsKey(id));
          _error =
              'Mahsulot ma’lumotlari o‘zgardi. Ro‘yxatni tekshirib, qayta tasdiqlang.';
        });
        return;
      }
      final completed = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => PrintDialog(
              storeId: widget.storeId,
              products: _selected.values.toList(),
              initialQuantities: Map.of(_counts),
              repository: widget.printing));
      if (mounted && completed == true) {
        setState(() {
          _selected.clear();
          _counts.clear();
        });
      }
    } catch (_) {
      if (mounted) setState(() => _error = 'Mahsulotlarni tekshirib bo‘lmadi.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _clear() async {
    final clear = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
                title: const Text('Yorliqlar ro‘yxati tozalansinmi?'),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('Bekor qilish')),
                  FilledButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      child: const Text('Tozalash'))
                ]));
    if (mounted && clear == true) {
      setState(() {
        _selected.clear();
        _counts.clear();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final searching = _search.text.trim().isNotEmpty;
    final rows = searching ? _matches : _selected.values.toList();
    final total = _counts.values.fold(0, (a, b) => a + b);
    return Scaffold(
      appBar: AppBar(
          title: const Text('Narx yorliqlari',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
          actions: [
            IconButton(
                tooltip: 'Chop etish tarixi',
                icon: const Icon(Icons.history),
                onPressed: _busy
                    ? null
                    : () => Navigator.push(
                        context,
                        MaterialPageRoute(
                            builder: (_) => PrintHistoryScreen(
                                storeId: widget.storeId,
                                repository: widget.printing)))),
            if (_selected.isNotEmpty)
              IconButton(
                  tooltip: 'Ro‘yxatni tozalash',
                  icon: const Icon(Icons.delete_outline),
                  onPressed: _busy ? null : _clear),
          ]),
      body: Column(children: [
        Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
            child: Row(children: [
              Expanded(
                  child: TextField(
                      controller: _search,
                      enabled: !_busy,
                      onChanged: _query,
                      onSubmitted: (value) {
                        if (RegExp(r'^\d+$').hasMatch(value.trim())) {
                          _resolve(value);
                        } else if (_matches.length == 1) {
                          _edit(_matches.first);
                        }
                      },
                      textInputAction: TextInputAction.search,
                      decoration: InputDecoration(
                          hintText: 'Nomi yoki shtrix-kodi',
                          prefixIcon: const Icon(Icons.search),
                          suffixIcon: searching
                              ? IconButton(
                                  icon: const Icon(Icons.close),
                                  onPressed: _clearSearch)
                              : null))),
              const SizedBox(width: 8),
              IconButton.filledTonal(
                  tooltip: 'Shtrix-kod skaneri',
                  onPressed: _busy ? null : _scan,
                  icon: const Icon(Icons.qr_code_scanner))
            ])),
        if (_busy && ModalRoute.of(context)?.isCurrent == true)
          const LinearProgressIndicator(),
        Expanded(
            child: ListView(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                children: [
              if (_error != null)
                Padding(
                    padding: const EdgeInsets.all(12),
                    child:
                        Text(_error!, style: TextStyle(color: colors.error))),
              if (!searching && rows.isEmpty)
                Padding(
                    padding: const EdgeInsets.symmetric(
                        vertical: 40, horizontal: 12),
                    child: Column(children: [
                      CircleAvatar(
                          radius: 32,
                          backgroundColor: colors.primaryContainer,
                          child: Icon(Icons.sell_outlined,
                              size: 30, color: colors.onPrimaryContainer)),
                      const SizedBox(height: 16),
                      Text('Hozircha tovar yo‘q',
                          style: Theme.of(context).textTheme.titleMedium),
                      const SizedBox(height: 6),
                      const Text(
                          'Mahsulotni qidiring yoki shtrix-kodini skanerlang.',
                          textAlign: TextAlign.center),
                      const SizedBox(height: 18),
                      OutlinedButton.icon(
                          onPressed: _busy ? null : _scan,
                          icon: const Icon(Icons.qr_code_scanner),
                          label: const Text('Skanerlash')),
                    ])),
              for (final item in rows)
                Card(
                    elevation: 0,
                    child: ListTile(
                        contentPadding:
                            const EdgeInsets.only(left: 12, right: 4),
                        onTap: _busy ? null : () => _edit(item),
                        title: Text(item.name,
                            maxLines: 2, overflow: TextOverflow.ellipsis),
                        subtitle: Text(
                            '${item.barcode ?? '—'}\n${CurrencyFormat.format(item.price)}'),
                        trailing: searching
                            ? const Icon(Icons.add_circle_outline)
                            : Row(mainAxisSize: MainAxisSize.min, children: [
                                TextButton.icon(
                                    onPressed: _busy ? null : () => _edit(item),
                                    icon: const Icon(Icons.edit_outlined,
                                        size: 16),
                                    label: Text('${_counts[item.id]} ta')),
                                IconButton(
                                    tooltip: 'Olib tashlash',
                                    onPressed: _busy
                                        ? null
                                        : () => setState(() {
                                              _selected.remove(item.id);
                                              _counts.remove(item.id);
                                            }),
                                    icon: const Icon(Icons.close, size: 18))
                              ])))
            ]))
      ]),
      bottomNavigationBar: SafeArea(
          top: false,
          minimum: const EdgeInsets.all(12),
          child: FilledButton.icon(
              onPressed: _busy || total == 0 ? null : _print,
              icon: const Icon(Icons.print_outlined),
              label:
                  Text(total == 0 ? 'Chop etish' : 'Chop etish · $total ta'))),
    );
  }
}

class _LabelQuantity extends StatefulWidget {
  final LocalProduct product;
  final int? initial;
  final int max;
  const _LabelQuantity(
      {required this.product, required this.initial, required this.max});
  @override
  State<_LabelQuantity> createState() => _LabelQuantityState();
}

class _LabelQuantityState extends State<_LabelQuantity> {
  late int count = widget.initial ?? 1;
  bool replace = true;
  @override
  Widget build(BuildContext context) {
    final item = widget.product;
    final valid = count > 0 && count <= widget.max;
    return SafeArea(
        top: false,
        child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(18, 0, 18, 16),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(item.name,
                      style: Theme.of(context).textTheme.titleLarge),
                  Text(item.barcode ?? ''),
                  const SizedBox(height: 14),
                  Wrap(spacing: 24, runSpacing: 8, children: [
                    Text('Narxi  ${CurrencyFormat.format(item.price)}'),
                    Text('Qoldiq  ${item.stockQuantity}')
                  ]),
                  const Divider(height: 28),
                  Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text('Yorliqlar soni'),
                        Text('$count',
                            style: Theme.of(context).textTheme.headlineSmall)
                      ]),
                  if (!valid)
                    Text('1 dan ${widget.max} gacha kiriting.',
                        style: TextStyle(
                            color: Theme.of(context).colorScheme.error)),
                  const SizedBox(height: 8),
                  for (final row in ['123', '456', '789', 'C0⌫'])
                    Row(children: [
                      for (final key in row.split(''))
                        Expanded(
                            child: Padding(
                                padding: const EdgeInsets.all(3),
                                child: OutlinedButton(
                                    onPressed: () => setState(() {
                                          if (key == 'C') {
                                            count = 0;
                                          } else if (key == '⌫') {
                                            count ~/= 10;
                                          } else if (replace || count < 1000) {
                                            count = (replace ? 0 : count * 10) +
                                                int.parse(key);
                                          }
                                          replace = false;
                                        }),
                                    child: Text(key,
                                        style: const TextStyle(fontSize: 18)))))
                    ]),
                  const SizedBox(height: 10),
                  Row(children: [
                    TextButton(
                        onPressed: () => Navigator.pop(context),
                        child: const Text('Bekor qilish')),
                    const SizedBox(width: 10),
                    Expanded(
                        child: FilledButton(
                            onPressed: valid
                                ? () => Navigator.pop(context, count)
                                : null,
                            child: Text(widget.initial == null
                                ? 'Qo‘shish'
                                : 'Saqlash')))
                  ])
                ])));
  }
}
