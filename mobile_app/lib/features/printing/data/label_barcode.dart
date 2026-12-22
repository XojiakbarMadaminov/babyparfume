import '../../products/data/barcode_guard.dart';

class LabelBarcode {
  static const _left = [
    '0001101',
    '0011001',
    '0010011',
    '0111101',
    '0100011',
    '0110001',
    '0101111',
    '0111011',
    '0110111',
    '0001011'
  ];
  static const _parity = [
    'LLLLLL',
    'LLGLGG',
    'LLGGLG',
    'LLGGGL',
    'LGLLGG',
    'LGGLLG',
    'LGGGLL',
    'LGLGLG',
    'LGLGGL',
    'LGGLGL'
  ];

  static final _widths = ('212222 222122 222221 121223 121322 131222 122213 122312 132212 221213 '
          '221312 231212 112232 122132 122231 113222 123122 123221 223211 221132 '
          '221231 213212 223112 312131 311222 321122 321221 312212 322112 322211 '
          '212123 212321 232121 111323 131123 131321 112313 132113 132311 211313 '
          '231113 231311 112133 112331 132131 113123 113321 133121 313121 211331 '
          '231131 213113 213311 213131 311123 311321 331121 312113 312311 332111 '
          '314111 221411 431111 111224 111422 121124 121421 141122 141221 112214 '
          '112412 122114 122411 142112 142211 241211 221114 413111 241112 134111 '
          '111242 121142 121241 114212 124112 124211 411212 421112 421211 212141 '
          '214121 412121 111143 111341 131141 114113 114311 411113 411311 113141 '
          '114131 311141 411131 211412 211214 211232 2331112')
      .split(' ');

  static String modules(String code, String format) {
    if (!RegExp(r'^[ -~]{1,24}$').hasMatch(code) || code.trim().isEmpty) {
      throw const FormatException('Shtrix-kod bo‘sh yoki 24 belgidan uzun.');
    }
    if (format != 'C128' &&
        code.length == 13 &&
        BarcodeGuard.validChecksum(code)) {
      final digits = code.split('').map(int.parse).toList();
      String invert(String bits) =>
          bits.split('').map((m) => m == '0' ? '1' : '0').join();
      final parity = _parity[digits[0]];
      final bits = StringBuffer('00000000000101');
      for (int i = 1; i <= 6; i++) {
        final left = _left[digits[i]];
        bits.write(parity[i - 1] == 'L'
            ? left
            : invert(left).split('').reversed.join());
      }
      bits.write('01010');
      for (final digit in digits.skip(7)) {
        bits.write(invert(_left[digit]));
      }
      return '${bits}1010000000';
    }
    if (format == 'EAN13') {
      throw const FormatException('EAN-13 shtrix-kodi noto‘g‘ri.');
    }
    final symbols = <int>[];
    if (RegExp(r'^\d{4,}$').hasMatch(code)) {
      symbols.add(105);
      for (int i = 0; i + 1 < code.length; i += 2) {
        symbols.add(int.parse(code.substring(i, i + 2)));
      }
      if (code.length.isOdd) {
        symbols.addAll([100, code.codeUnitAt(code.length - 1) - 32]);
      }
    } else {
      symbols.add(104);
      symbols.addAll(code.codeUnits.map((c) => c - 32));
    }
    int checksum = symbols.first;
    for (int i = 1; i < symbols.length; i++) {
      checksum += symbols[i] * i;
    }
    final bits = StringBuffer('0000000000');
    for (final index in [...symbols, checksum % 103, 106]) {
      bool black = true;
      for (final width in _widths[index].codeUnits) {
        bits.write((black ? '1' : '0') * (width - 48));
        black = !black;
      }
    }
    return '${bits}0000000000';
  }
}
