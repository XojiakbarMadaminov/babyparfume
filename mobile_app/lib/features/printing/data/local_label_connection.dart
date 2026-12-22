import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:cryptography/cryptography.dart';

abstract interface class LabelChannel {
  Future<Map<String, dynamic>> send(Uint8List bytes);
  void close();
}

class LocalLabelConnection implements LabelChannel {
  final SecureSocket _socket;
  final StreamIterator<String> _lines;
  LocalLabelConnection._(this._socket)
      : _lines = StreamIterator(_socket
            .cast<List<int>>()
            .transform(utf8.decoder)
            .transform(const LineSplitter()));

  static bool isPrivate(String host) {
    final bytes = InternetAddress.tryParse(host)?.rawAddress;
    return bytes != null &&
        bytes.length == 4 &&
        (bytes[0] == 10 ||
            bytes[0] == 192 && bytes[1] == 168 ||
            bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31);
  }

  static Future<LabelChannel?> connect(Map<String, dynamic> lan) async {
    if (lan['addresses'] is! List ||
        lan['ticket'] is! String ||
        !RegExp(r'^[0-9a-f]{64}$')
            .hasMatch(lan['fingerprint']?.toString() ?? '')) return null;
    bool matches(X509Certificate certificate) {
      final digest = Sha256().toSync().hashSync(certificate.der);
      return digest.bytes
              .map((v) => v.toRadixString(16).padLeft(2, '0'))
              .join() ==
          lan['fingerprint'];
    }

    for (final host in (lan['addresses'] as List)
        .whereType<String>()
        .where(isPrivate)
        .take(8)) {
      SecureSocket? socket;
      try {
        final ip = InternetAddress(host);
        final raw = await Socket.connect(ip, 19463,
            timeout: const Duration(milliseconds: 700));
        try {
          socket = await SecureSocket.secure(raw,
                  host: host,
                  context: SecurityContext(withTrustedRoots: false),
                  onBadCertificate: matches)
              .timeout(const Duration(seconds: 2));
        } catch (_) {
          raw.destroy();
          rethrow;
        }
        final certificate = socket.peerCertificate;
        if (certificate == null || !matches(certificate)) {
          throw const HandshakeException();
        }
        final channel = LocalLabelConnection._(socket);
        final reply = await channel
            ._exchange(utf8.encode(lan['ticket'] as String))
            .timeout(const Duration(seconds: 2));
        if (reply == 'OK') return channel;
      } catch (_) {
        // No print request is written before the pinned agent accepts the ticket.
      }
      socket?.destroy();
    }
    return null;
  }

  Future<String> _exchange(List<int> bytes) async {
    _socket.add((ByteData(4)..setUint32(0, bytes.length)).buffer.asUint8List());
    _socket.add(bytes);
    await _socket.flush();
    if (!await _lines.moveNext()) {
      throw const SocketException('Agent bilan aloqa uzildi.');
    }
    return _lines.current;
  }

  @override
  Future<Map<String, dynamic>> send(Uint8List bytes) async =>
      jsonDecode(await _exchange(bytes).timeout(const Duration(seconds: 45)))
          as Map<String, dynamic>;

  @override
  void close() => _socket.destroy();
}
