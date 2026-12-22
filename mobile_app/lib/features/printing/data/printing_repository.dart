import 'dart:convert';
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:sqflite/sqflite.dart';
import '../../../core/api/api_client.dart';
import '../../../core/database/app_database.dart';
import '../../../core/storage/secure_storage.dart';
import '../../../core/printing/print_intent.dart';
import '../../../core/lease/lease_manager.dart';
import 'local_label_connection.dart';

class PrintingRepository {
  final ApiClient api;
  final Future<Database> Function() _getDb;
  final DateTime Function() _now;
  final Future<LabelChannel?> Function(Map<String, dynamic>) _connect;
  final Future<DateTime> Function()? _serverClock;
  PrintingRepository(
      {ApiClient? apiClient,
      Future<LabelChannel?> Function(Map<String, dynamic>)? connect,
      Future<DateTime> Function()? serverClock,
      Future<Database> Function()? getDb,
      DateTime Function()? now})
      : _connect = connect ?? LocalLabelConnection.connect,
        _serverClock = serverClock,
        api = apiClient ?? ApiClient(storage: SecureStorageService()),
        _getDb = getDb ?? AppDatabase.getInstance,
        _now = now ?? DateTime.now;

  Future<Map<String, dynamic>> options(String storeId) async {
    try {
      final data = Map<String, dynamic>.from(
          (await api.get('/stores/$storeId/printing/options')).data['data']
              as Map);
      final db = await _getDb();
      await db.insert(
          'sync_state',
          {
            'key': 'printing_options',
            'value': jsonEncode({...data, 'store_id': storeId})
          },
          conflictAlgorithm: ConflictAlgorithm.replace);
      return data;
    } on DioException catch (e) {
      if ([403, 404].contains(e.response?.statusCode)) {
        final db = await _getDb();
        await db.delete('sync_state',
            where: 'key = ?', whereArgs: ['printing_options']);
      }
      rethrow;
    }
  }

  Future<Map<String, dynamic>?> _cachedOptions(String storeId) async {
    final rows = await (await _getDb())
        .query('sync_state', where: 'key = ?', whereArgs: ['printing_options']);
    if (rows.isEmpty) return null;
    final value = jsonDecode(rows.single['value'] as String);
    return value is Map<String, dynamic> && value['store_id'] == storeId
        ? value
        : null;
  }

  Future<Map<String, dynamic>> labelOptions(String storeId) async {
    try {
      final cached = await _cachedOptions(storeId);
      if (cached?['lan'] is Map &&
          (cached!['lan']['expires'] as int) > await _localTime()) {
        return cached;
      }
    } catch (_) {}
    return options(storeId);
  }

  Future<int> _localTime() async {
    if (_serverClock != null) {
      return (await _serverClock()).millisecondsSinceEpoch ~/ 1000;
    }
    final lease = LeaseManager(storage: api.storage);
    try {
      return (await lease.serverNow()).millisecondsSinceEpoch ~/ 1000;
    } finally {
      lease.dispose();
    }
  }

  Future<Map<String, dynamic>?> localLabels(
      String storeId,
      String id,
      Map<String, dynamic> lan,
      Map<String, dynamic> profile,
      List<Map<String, dynamic>> pages) async {
    final now = await _localTime();
    if (now >= lan['expires']) return null;
    final data = utf8.encode(jsonEncode({
      'id': id,
      'profile_id': profile['id'],
      'version': profile['version'],
      'requested_at': now,
      'pages': pages
    }));
    if (data.length > 8 * 1024 * 1024) return null;
    final channel = await _connect(lan);
    if (channel == null) return null;
    final job = <String, dynamic>{
      'id': id,
      'store_id': storeId,
      'agent_id': lan['agent_id'],
      'local': true,
      'document_type': 'barcode',
      'profile_name': profile['name'],
      'printer_name': profile['printer_name'],
      'status': 'unknown',
      'created_at': DateTime.fromMillisecondsSinceEpoch(now * 1000, isUtc: true)
          .toIso8601String(),
      'total_labels': pages.fold<int>(0, (sum, p) => sum + (p['copies'] as int))
    };
    try {
      final db = await _getDb();
      await db.insert(
          'sync_state', {'key': 'lan_label_$id', 'value': jsonEncode(job)},
          conflictAlgorithm: ConflictAlgorithm.abort);
      return await _receiveLocal(db, channel, job, data);
    } finally {
      channel.close();
    }
  }

  Future<Map<String, dynamic>> _receiveLocal(Database db, LabelChannel channel,
      Map<String, dynamic> job, Uint8List data) async {
    try {
      final response = await channel.send(data);
      if (response['id'] != job['id'] ||
          !['spooled', 'unknown', 'rejected', 'failed_before_submission']
              .contains(response['status'])) {
        return job;
      }
      final result = {
        ...job,
        'status': response['status'],
        'message': response['message']
      };
      await db.update('sync_state', {'value': jsonEncode(result)},
          where: 'key = ?', whereArgs: ['lan_label_${job['id']}']);
      return result;
    } catch (_) {
      return job;
    }
  }

  Future<Map<String, dynamic>> localStatus(
      String storeId, Map<String, dynamic> job) async {
    final lan = (await labelOptions(storeId))['lan'];
    if (lan is! Map<String, dynamic> ||
        job['agent_id'] != lan['agent_id'] ||
        job['store_id'] != storeId ||
        await _localTime() >= lan['expires']) {
      throw StateError('Asl kompyuterga ulanib holatni tekshiring.');
    }
    final channel = await _connect(lan);
    if (channel == null) {
      throw StateError('Do‘kon tarmog‘iga ulanib qayta tekshiring.');
    }
    try {
      return await _receiveLocal(await _getDb(), channel, job,
          utf8.encode(jsonEncode({'id': job['id']})));
    } finally {
      channel.close();
    }
  }

  Future<Map<String, dynamic>> preview(
          String storeId, Map<String, dynamic> payload) async =>
      Map<String, dynamic>.from(
          (await api.post('/stores/$storeId/printing/preview', data: payload))
              .data['data'] as Map);

  Future<Uint8List> pdf(String path) async => Uint8List.fromList(
      (await api.get(path, options: Options(responseType: ResponseType.bytes)))
          .data as List<int>);

  Future<Map<String, dynamic>?> automatic(
      String storeId, String receiptId) async {
    var saved = await receiptIntent(receiptId);
    if (saved != null) {
      if (saved['store_id'] != storeId) {
        throw StateError('Chek boshqa do‘konga tegishli.');
      }
      if ((saved['payload'] as Map)['trigger'] != 'automatic') return null;
      if (['accepted', 'attempting'].contains(saved['state'])) {
        return retry((saved['payload'] as Map)['client_job_id'].toString());
      }
      if (saved['state'] != 'new') return null;
    }

    final settings = await options(storeId);
    if (settings['auto_print_receipt'] != true) {
      if (saved != null) await _skipAutomatic(receiptId, saved);
      return null;
    }
    if (saved == null) {
      final db = await _getDb();
      await db.transaction((txn) async {
        final existing = await txn.query('sync_state',
            where: 'key = ?', whereArgs: ['print_receipt_$receiptId']);
        if (existing.isNotEmpty) return;
        final rows = await txn.query('offline_sales',
            where: 'local_sale_id = ? AND store_id = ?',
            whereArgs: [receiptId, storeId]);
        if (rows.isEmpty) throw StateError('Saqlangan chek topilmadi.');
        await PrintIntent.automatic(txn, storeId, rows.first);
      });
      saved = await receiptIntent(receiptId);
    }
    if (saved == null) {
      throw StateError('Admin standart chek profili va printerni biriktirsin.');
    }
    if ((saved['payload'] as Map)['trigger'] != 'automatic') return null;
    return retry((saved['payload'] as Map)['client_job_id'].toString());
  }

  Future<void> _skipAutomatic(
      String receiptId, Map<String, dynamic> saved) async {
    final id = (saved['payload'] as Map)['client_job_id'].toString();
    await (await _getDb()).transaction((txn) async {
      final rows = await txn.query('sync_state',
          where: 'key = ?', whereArgs: ['print_intent_$id']);
      if (rows.isEmpty) return;
      final current = Map<String, dynamic>.from(
          jsonDecode(rows.first['value'] as String) as Map);
      if (current['state'] != 'new' ||
          (current['payload'] as Map)['trigger'] != 'automatic') return;
      current['state'] = 'skipped';
      await txn.update('sync_state', {'value': jsonEncode(current)},
          where: 'key = ?', whereArgs: ['print_intent_$id']);
      await txn.delete('sync_state',
          where: 'key = ? AND value = ?',
          whereArgs: ['print_receipt_$receiptId', id]);
    });
  }

  Future<Map<String, dynamic>?> intent(String id) async {
    final db = await _getDb();
    final rows = await db
        .query('sync_state', where: 'key = ?', whereArgs: ['print_intent_$id']);
    return rows.isEmpty
        ? null
        : Map<String, dynamic>.from(
            jsonDecode(rows.first['value'] as String) as Map);
  }

  Future<void> _save(String id, Map<String, dynamic> value) async {
    final db = await _getDb();
    await db.insert(
        'sync_state', {'key': 'print_intent_$id', 'value': jsonEncode(value)},
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<Map<String, dynamic>> submit(
      String storeId, Map<String, dynamic> payload,
      {String? receiptId, String? reprintOf}) async {
    final id = payload['client_job_id'].toString();
    var saved = await intent(id);
    payload = {
      ...payload,
      'requested_at': (saved?['payload'] as Map?)?['requested_at'] ??
          _now().toUtc().toIso8601String()
    };
    if (saved == null) {
      saved = {
        'payload': payload,
        'created_at': _now().toUtc().toIso8601String(),
        'state': 'new',
        'store_id': storeId,
        'receipt_id': receiptId,
        'reprint_of': reprintOf
      };
      final db = await _getDb();
      var targetId = id;
      await db.transaction((txn) async {
        if (receiptId != null && reprintOf == null) {
          final references = await txn.query('sync_state',
              where: 'key = ?', whereArgs: ['print_receipt_$receiptId']);
          if (references.isNotEmpty && references.first['value'] != id) {
            final previousId = references.first['value'].toString();
            final previous = await txn.query('sync_state',
                where: 'key = ?', whereArgs: ['print_intent_$previousId']);
            if (previous.isNotEmpty) {
              final intent =
                  jsonDecode(previous.first['value'] as String) as Map;
              if (intent['store_id'] != storeId) {
                throw StateError('Chek boshqa do‘konga tegishli.');
              }
              if (['new', 'attempting', 'accepted'].contains(intent['state'])) {
                targetId = previousId;
                return;
              }
            }
          }
        }
        await txn.insert('sync_state',
            {'key': 'print_intent_$id', 'value': jsonEncode(saved)},
            conflictAlgorithm: ConflictAlgorithm.abort);
        if (receiptId != null) {
          await txn.insert(
              'sync_state', {'key': 'print_receipt_$receiptId', 'value': id},
              conflictAlgorithm: ConflictAlgorithm.replace);
        }
      });
      if (targetId != id) return retry(targetId);
    } else if (saved['store_id'] != storeId ||
        jsonEncode(saved['payload']) != jsonEncode(payload)) {
      throw StateError('Chop etish so‘rovi ma’lumoti o‘zgargan.');
    }
    return retry(id);
  }

  Future<Map<String, dynamic>> retry(String id) async {
    final saved = await intent(id);
    if (saved == null) throw StateError('Chop etish so‘rovi topilmadi.');
    final storeId = saved['store_id'].toString();
    if (saved['result'] is Map) {
      return status(storeId, (saved['result'] as Map)['id'].toString());
    }
    if (saved['state'] != 'new') {
      try {
        final found = Map<String, dynamic>.from(
            (await api.get('/stores/$storeId/print-jobs/by-client/$id'))
                .data['data'] as Map);
        saved['result'] = found;
        saved['state'] = 'accepted';
        await _save(id, saved);
        return found;
      } on DioException catch (error) {
        if (error.response?.statusCode != 404) rethrow;
      }
    }
    final age = _now()
        .toUtc()
        .difference(DateTime.parse(saved['created_at'].toString()).toUtc());
    if (age >= const Duration(minutes: 10) ||
        age < const Duration(seconds: -5)) {
      saved['state'] = 'expired';
      await _save(id, saved);
      throw StateError('Chop etish muddati tugagan. Yangi tasdiq kerak.');
    }
    saved['state'] = 'attempting';
    await _save(id, saved);
    final parent = saved['reprint_of'];
    final endpoint = parent == null
        ? '/stores/$storeId/print-jobs'
        : '/stores/$storeId/print-jobs/$parent/reprint';
    late final Response response;
    try {
      response = await api.post(endpoint, data: saved['payload']);
    } on DioException catch (error) {
      if (isRejected(error)) {
        saved['state'] = 'rejected';
        await _save(id, saved);
      }
      rethrow;
    }
    final result = Map<String, dynamic>.from(response.data['data'] as Map);
    saved['result'] = result;
    saved['state'] = 'accepted';
    await _save(id, saved);
    return result;
  }

  Future<Map<String, dynamic>?> receiptIntent(String receiptId) async {
    final db = await _getDb();
    final rows = await db.query('sync_state',
        where: 'key = ?', whereArgs: ['print_receipt_$receiptId']);
    return rows.isEmpty ? null : intent(rows.first['value'].toString());
  }

  Future<Map<String, dynamic>> receiptSource(String receiptId) async {
    final db = await _getDb();
    final rows = await db.query('offline_sales',
        where: 'local_sale_id = ?', whereArgs: [receiptId]);
    if (rows.isEmpty) throw StateError('Saqlangan chek topilmadi.');
    String? name;
    final client = rows.first['client_id'];
    if (client != null) {
      final clients =
          await db.query('clients', where: 'id = ?', whereArgs: [client]);
      if (clients.isNotEmpty) name = clients.first['full_name']?.toString();
    }
    return PrintIntent.receiptSource(rows.first, clientName: name);
  }

  Future<Map<String, dynamic>> status(String storeId, String jobId) async =>
      Map<String, dynamic>.from(
          (await api.get('/stores/$storeId/print-jobs/$jobId')).data['data']
              as Map);
  Future<List<Map<String, dynamic>>> history(String storeId) async {
    final rows = await (await _getDb()).query('sync_state',
        where: 'key GLOB ?',
        whereArgs: ['lan_label_*'],
        orderBy: 'rowid DESC',
        limit: 50);
    final jobs = rows
        .map((r) => jsonDecode(r['value'] as String) as Map<String, dynamic>)
        .where((j) => j['store_id'] == storeId)
        .toList();
    try {
      final response = await api.get('/stores/$storeId/print-jobs');
      jobs.addAll((response.data['data'] as List).cast<Map<String, dynamic>>());
    } on DioException catch (error) {
      if (jobs.isEmpty || error.response != null) rethrow;
    }
    jobs.sort((a, b) => (DateTime.tryParse(b['created_at'].toString())
                ?.millisecondsSinceEpoch ??
            0)
        .compareTo(DateTime.tryParse(a['created_at'].toString())
                ?.millisecondsSinceEpoch ??
            0));
    return jobs;
  }

  Future<void> cancel(String storeId, String id) async =>
      api.post('/stores/$storeId/print-jobs/$id/cancel');

  static bool isRejected(Object error) =>
      error is DioException &&
      ([400, 403, 404, 422].contains(error.response?.statusCode) ||
          (error.response?.statusCode == 409 &&
              error.response?.data is Map &&
              error.response?.data['message'] == 'profile_stale'));

  static String error(Object e) {
    if (e is DioException) {
      final data = e.response?.data;
      if (data is Map && data['errors'] is Map) {
        return (data['errors'] as Map)
            .values
            .expand((v) => v is List ? v : [v])
            .join('\n');
      }
      if (data is Map &&
          data['message'] is String &&
          (e.response?.statusCode ?? 500) < 500) {
        return data['message'] == 'profile_stale'
            ? 'Admin qog‘oz profilini o‘zgartirgan. Sozlamalarni yangilab, qayta tasdiqlang.'
            : data['message'] as String;
      }
      return 'Server bilan aloqa yakunlanmadi. Tarmoqni tekshiring.';
    }
    if (e is FormatException) return e.message;
    return e.toString().replaceFirst('Bad state: ', '');
  }

  static String statusLabel(String state) =>
      const {
        'queued': 'Kompyuter yoki printer kutilmoqda',
        'claimed': 'Kompyuter qabul qildi',
        'rendering': 'Hujjat tayyorlanmoqda',
        'submitting': 'Printerga uzatilmoqda',
        'spooled': 'Printer navbatiga yuborildi',
        'completed_reported': 'Driver yakunlangan deb bildirdi',
        'unknown': 'Chiqish holati noma’lum — printerni tekshiring',
        'rejected': 'Topshiriq qabul qilinmadi',
        'failed_before_submission': 'Printerga yuborilmadi',
        'expired': '10 daqiqa tugadi — yangi tasdiq kerak',
        'cancelled': 'Bekor qilingan',
      }[state] ??
      state;
}
