import 'dart:convert';
import 'dart:typed_data';

/// Pure-Dart ISO/IEC 18004 QR Code Byte-Mode (ECC Level L) matrix encoder
/// supporting Versions 1–18 (up to 718 UTF-8 bytes) for offline Mesh identity
/// proofs (`relaychat.mesh.id.v1`), Nostr `npub`, and MLS device-pairing tokens.
class QrCodeMatrix {
  const QrCodeMatrix._({
    required this.version,
    required this.size,
    required this.modules,
  });

  /// Encodes [text] as UTF-8 in QR Byte Mode (ECC Level L) with optimal mask selection.
  factory QrCodeMatrix.fromString(String text) =>
      QrCodeMatrix.fromBytes(utf8.encode(text));

  /// Encodes raw [bytes] in QR Byte Mode (ECC Level L, Versions 1–18).
  factory QrCodeMatrix.fromBytes(List<int> bytes) {
    final spec = _selectVersion(bytes.length);
    final dataCodewords = _encodeDataCodewords(bytes, spec);
    final finalCodewords = _interleaveWithReedSolomon(dataCodewords, spec);
    final size = 17 + spec.version * 4;

    final baseGrid = List<Uint8List>.generate(size, (_) => Uint8List(size));
    final isFunction = List<Uint8List>.generate(size, (_) => Uint8List(size));

    _drawFunctionPatterns(baseGrid, isFunction, spec.version, size);
    _placeDataBits(baseGrid, isFunction, finalCodewords, size);

    var bestMask = 0;
    var bestPenalty = 0x7fffffff;
    late List<Uint8List> bestGrid;

    for (var mask = 0; mask < 8; mask++) {
      final candidate = List<Uint8List>.generate(
        size,
        (r) => Uint8List.fromList(baseGrid[r]),
      );
      _applyMask(candidate, isFunction, mask, size);
      _drawFormatBits(candidate, mask, size);
      final penalty = _computePenalty(candidate, size);
      if (penalty < bestPenalty) {
        bestPenalty = penalty;
        bestMask = mask;
        bestGrid = candidate;
      }
    }
    // Keep bestMask referenced for deterministic clarity.
    assert(bestMask >= 0 && bestMask < 8);
    return QrCodeMatrix._(
      version: spec.version,
      size: size,
      modules: List<List<bool>>.unmodifiable(
        List<List<bool>>.generate(
          size,
          (r) => List<bool>.unmodifiable(
            List<bool>.generate(size, (c) => bestGrid[r][c] != 0,
                growable: false),
          ),
          growable: false,
        ),
      ),
    );
  }

  final int version;
  final int size;
  final List<List<bool>> modules;

  bool isDark(int row, int col) {
    if (row < 0 || row >= size || col < 0 || col >= size) return false;
    return modules[row][col];
  }
}

class _VersionSpec {
  const _VersionSpec(this.version, this.ecPerBlock, this.blockDataSizes,
      this.alignmentCenters);

  final int version;
  final int ecPerBlock;
  final List<int> blockDataSizes;
  final List<int> alignmentCenters;

  int get totalDataCodewords =>
      blockDataSizes.fold<int>(0, (acc, n) => acc + n);
}

const List<_VersionSpec> _levelLSpecs = [
  _VersionSpec(1, 7, [19], []),
  _VersionSpec(2, 10, [34], [6, 18]),
  _VersionSpec(3, 15, [55], [6, 22]),
  _VersionSpec(4, 20, [80], [6, 26]),
  _VersionSpec(5, 26, [108], [6, 30]),
  _VersionSpec(6, 18, [68, 68], [6, 34]),
  _VersionSpec(7, 20, [78, 78], [6, 22, 38]),
  _VersionSpec(8, 24, [97, 97], [6, 24, 42]),
  _VersionSpec(9, 30, [116, 116], [6, 26, 46]),
  _VersionSpec(10, 18, [68, 68, 69, 69], [6, 28, 50]),
  _VersionSpec(11, 20, [81, 81, 81, 81], [6, 30, 54]),
  _VersionSpec(12, 24, [92, 92, 93, 93], [6, 32, 58]),
  _VersionSpec(13, 26, [107, 107, 107, 107], [6, 34, 62]),
  _VersionSpec(14, 30, [115, 115, 115, 116], [6, 26, 46, 66]),
  _VersionSpec(15, 22, [87, 87, 87, 87, 87, 88], [6, 26, 48, 70]),
  _VersionSpec(16, 24, [98, 98, 98, 98, 98, 99], [6, 26, 50, 74]),
  _VersionSpec(17, 28, [107, 108, 108, 108, 108, 108], [6, 30, 54, 78]),
  _VersionSpec(18, 30, [120, 120, 120, 120, 120, 121], [6, 30, 56, 82]),
];

_VersionSpec _selectVersion(int byteLen) {
  for (final spec in _levelLSpecs) {
    final countBits = spec.version <= 9 ? 8 : 16;
    final neededBits = 4 + countBits + byteLen * 8;
    if (neededBits <= spec.totalDataCodewords * 8) {
      return spec;
    }
  }
  throw ArgumentError.value(
    byteLen,
    'bytes',
    'QR payload exceeds Version 18-L capacity (718 bytes)',
  );
}

Uint8List _encodeDataCodewords(List<int> bytes, _VersionSpec spec) {
  final capacityBits = spec.totalDataCodewords * 8;
  final bits = <int>[];

  void appendBits(int value, int bitCount) {
    for (var i = bitCount - 1; i >= 0; i--) {
      bits.add((value >> i) & 1);
    }
  }

  // Byte mode indicator = 0100.
  appendBits(0x4, 4);
  appendBits(bytes.length, spec.version <= 9 ? 8 : 16);
  for (final b in bytes) {
    appendBits(b & 0xff, 8);
  }

  final terminator =
      capacityBits - bits.length < 4 ? capacityBits - bits.length : 4;
  appendBits(0, terminator);
  while (bits.length % 8 != 0) {
    bits.add(0);
  }

  final out = Uint8List(spec.totalDataCodewords);
  final filledBytes = bits.length ~/ 8;
  for (var i = 0; i < filledBytes; i++) {
    var v = 0;
    for (var b = 0; b < 8; b++) {
      v = (v << 1) | bits[i * 8 + b];
    }
    out[i] = v;
  }
  const padBytes = [0xEC, 0x11];
  for (var i = filledBytes; i < out.length; i++) {
    out[i] = padBytes[(i - filledBytes) & 1];
  }
  return out;
}

int _gfMul(int x, int y) {
  var z = 0;
  for (var i = 7; i >= 0; i--) {
    z = (z << 1) ^ ((z >> 7) * 0x11D);
    z ^= ((y >> i) & 1) * x;
  }
  return z;
}

Uint8List _rsDivisor(int degree) {
  final result = Uint8List(degree);
  result[degree - 1] = 1;
  var root = 1;
  for (var i = 0; i < degree; i++) {
    for (var j = 0; j < degree; j++) {
      result[j] = _gfMul(result[j], root);
      if (j + 1 < degree) {
        result[j] ^= result[j + 1];
      }
    }
    root = _gfMul(root, 0x02);
  }
  return result;
}

Uint8List _rsRemainder(Uint8List data, Uint8List divisor) {
  final rem = Uint8List(divisor.length);
  for (final b in data) {
    final factor = b ^ rem[0];
    for (var i = 0; i < rem.length - 1; i++) {
      rem[i] = rem[i + 1] ^ _gfMul(divisor[i], factor);
    }
    rem[rem.length - 1] = _gfMul(divisor.last, factor);
  }
  return rem;
}

Uint8List _interleaveWithReedSolomon(Uint8List data, _VersionSpec spec) {
  final divisor = _rsDivisor(spec.ecPerBlock);
  final dataBlocks = <Uint8List>[];
  final ecBlocks = <Uint8List>[];
  var offset = 0;
  var maxDataLen = 0;
  for (final len in spec.blockDataSizes) {
    final slice = Uint8List.sublistView(data, offset, offset + len);
    offset += len;
    dataBlocks.add(slice);
    ecBlocks.add(_rsRemainder(slice, divisor));
    if (len > maxDataLen) maxDataLen = len;
  }

  final out = <int>[];
  for (var i = 0; i < maxDataLen; i++) {
    for (final block in dataBlocks) {
      if (i < block.length) out.add(block[i]);
    }
  }
  for (var i = 0; i < spec.ecPerBlock; i++) {
    for (final ec in ecBlocks) {
      out.add(ec[i]);
    }
  }
  return Uint8List.fromList(out);
}

void _setFuncModule(
  List<Uint8List> grid,
  List<Uint8List> isFunc,
  int r,
  int c,
  bool dark,
) {
  grid[r][c] = dark ? 1 : 0;
  isFunc[r][c] = 1;
}

void _drawFinderPattern(
  List<Uint8List> grid,
  List<Uint8List> isFunc,
  int centerR,
  int centerC,
  int size,
) {
  for (var dr = -4; dr <= 4; dr++) {
    for (var dc = -4; dc <= 4; dc++) {
      final r = centerR + dr;
      final c = centerC + dc;
      if (r < 0 || r >= size || c < 0 || c >= size) continue;
      final dist = dr.abs() > dc.abs() ? dr.abs() : dc.abs();
      _setFuncModule(grid, isFunc, r, c, dist != 2 && dist != 4);
    }
  }
}

void _drawAlignmentPattern(
  List<Uint8List> grid,
  List<Uint8List> isFunc,
  int centerR,
  int centerC,
) {
  for (var dr = -2; dr <= 2; dr++) {
    for (var dc = -2; dc <= 2; dc++) {
      final dist = dr.abs() > dc.abs() ? dr.abs() : dc.abs();
      _setFuncModule(grid, isFunc, centerR + dr, centerC + dc, dist != 1);
    }
  }
}

void _drawFunctionPatterns(
  List<Uint8List> grid,
  List<Uint8List> isFunc,
  int version,
  int size,
) {
  for (var i = 0; i < size; i++) {
    _setFuncModule(grid, isFunc, 6, i, i.isEven);
    _setFuncModule(grid, isFunc, i, 6, i.isEven);
  }
  _drawFinderPattern(grid, isFunc, 3, 3, size);
  _drawFinderPattern(grid, isFunc, 3, size - 4, size);
  _drawFinderPattern(grid, isFunc, size - 4, 3, size);

  final align = _levelLSpecs[version - 1].alignmentCenters;
  for (var i = 0; i < align.length; i++) {
    for (var j = 0; j < align.length; j++) {
      if ((i == 0 && j == 0) ||
          (i == 0 && j == align.length - 1) ||
          (i == align.length - 1 && j == 0)) {
        continue;
      }
      _drawAlignmentPattern(grid, isFunc, align[i], align[j]);
    }
  }

  // Reserve format info & dark module.
  for (var i = 0; i <= 8; i++) {
    if (i != 6) {
      isFunc[8][i] = 1;
      isFunc[i][8] = 1;
    }
  }
  for (var i = 0; i < 8; i++) {
    isFunc[8][size - 1 - i] = 1;
    isFunc[size - 1 - i][8] = 1;
  }
  _setFuncModule(grid, isFunc, size - 8, 8, true);

  // Version info for V7+.
  if (version >= 7) {
    var rem = version;
    for (var i = 0; i < 12; i++) {
      rem = (rem << 1) ^ ((rem >> 11) * 0x1F25);
    }
    final bits = (version << 12) | rem;
    for (var i = 0; i < 18; i++) {
      final dark = ((bits >> i) & 1) != 0;
      final a = size - 11 + (i % 3);
      final b = i ~/ 3;
      _setFuncModule(grid, isFunc, a, b, dark);
      _setFuncModule(grid, isFunc, b, a, dark);
    }
  }
}

void _placeDataBits(
  List<Uint8List> grid,
  List<Uint8List> isFunc,
  Uint8List codewords,
  int size,
) {
  var bitIdx = 0;
  final totalBits = codewords.length * 8;
  for (var right = size - 1; right >= 1; right -= 2) {
    if (right == 6) right = 5;
    for (var vert = 0; vert < size; vert++) {
      for (var j = 0; j < 2; j++) {
        final col = right - j;
        final upward = ((right + 1) & 2) == 0;
        final row = upward ? size - 1 - vert : vert;
        if (isFunc[row][col] == 0 && bitIdx < totalBits) {
          final byte = codewords[bitIdx >> 3];
          final dark = ((byte >> (7 - (bitIdx & 7))) & 1) != 0;
          grid[row][col] = dark ? 1 : 0;
          bitIdx++;
        }
      }
    }
  }
}

void _applyMask(
  List<Uint8List> grid,
  List<Uint8List> isFunc,
  int mask,
  int size,
) {
  for (var r = 0; r < size; r++) {
    for (var c = 0; c < size; c++) {
      if (isFunc[r][c] != 0) continue;
      final invert = switch (mask) {
        0 => (r + c) % 2 == 0,
        1 => r % 2 == 0,
        2 => c % 3 == 0,
        3 => (r + c) % 3 == 0,
        4 => ((r ~/ 2) + (c ~/ 3)) % 2 == 0,
        5 => (r * c) % 2 + (r * c) % 3 == 0,
        6 => ((r * c) % 2 + (r * c) % 3) % 2 == 0,
        _ => ((r + c) % 2 + (r * c) % 3) % 2 == 0,
      };
      if (invert) grid[r][c] ^= 1;
    }
  }
}

void _drawFormatBits(List<Uint8List> grid, int mask, int size) {
  // ECC Level L format bits = 01.
  final data = (0x01 << 3) | mask;
  var rem = data;
  for (var i = 0; i < 10; i++) {
    rem = (rem << 1) ^ ((rem >> 9) * 0x537);
  }
  final bits = ((data << 10) | rem) ^ 0x5412;

  for (var i = 0; i <= 5; i++) {
    grid[8][i] = (bits >> i) & 1;
  }
  grid[8][7] = (bits >> 6) & 1;
  grid[8][8] = (bits >> 7) & 1;
  grid[7][8] = (bits >> 8) & 1;
  for (var i = 9; i < 15; i++) {
    grid[14 - i][8] = (bits >> i) & 1;
  }

  for (var i = 0; i < 8; i++) {
    grid[8][size - 1 - i] = (bits >> i) & 1;
  }
  for (var i = 8; i < 15; i++) {
    grid[size - 15 + i][8] = (bits >> i) & 1;
  }
  grid[size - 8][8] = 1;
}

int _computePenalty(List<Uint8List> grid, int size) {
  var penalty = 0;
  // Adjacent runs in rows and columns.
  for (var r = 0; r < size; r++) {
    var runColor = grid[r][0];
    var runLen = 1;
    for (var c = 1; c < size; c++) {
      if (grid[r][c] == runColor) {
        runLen++;
        if (runLen == 5) {
          penalty += 3;
        } else if (runLen > 5) {
          penalty += 1;
        }
      } else {
        runColor = grid[r][c];
        runLen = 1;
      }
    }
  }
  for (var c = 0; c < size; c++) {
    var runColor = grid[0][c];
    var runLen = 1;
    for (var r = 1; r < size; r++) {
      if (grid[r][c] == runColor) {
        runLen++;
        if (runLen == 5) {
          penalty += 3;
        } else if (runLen > 5) {
          penalty += 1;
        }
      } else {
        runColor = grid[r][c];
        runLen = 1;
      }
    }
  }
  // Rule 2: 2x2 same-color blocks.
  for (var r = 0; r < size - 1; r++) {
    for (var c = 0; c < size - 1; c++) {
      final v = grid[r][c];
      if (v == grid[r][c + 1] &&
          v == grid[r + 1][c] &&
          v == grid[r + 1][c + 1]) {
        penalty += 3;
      }
    }
  }
  // Rule 3: ISO/IEC 18004 finder-like 1:1:3:1:1 patterns preceded or followed
  // by 4 light modules in rows and columns (+40 each).
  for (var r = 0; r < size; r++) {
    var bits = 0;
    for (var c = 0; c < size; c++) {
      bits = ((bits << 1) & 0x7FF) | grid[r][c];
      if (c >= 10 && (bits == 0x5D0 || bits == 0x05D)) {
        penalty += 40;
      }
    }
  }
  for (var c = 0; c < size; c++) {
    var bits = 0;
    for (var r = 0; r < size; r++) {
      bits = ((bits << 1) & 0x7FF) | grid[r][c];
      if (r >= 10 && (bits == 0x5D0 || bits == 0x05D)) {
        penalty += 40;
      }
    }
  }
  // Rule 4: Dark/light module balance deviation from 50% in 5% increments.
  var darkCount = 0;
  for (var r = 0; r < size; r++) {
    for (var c = 0; c < size; c++) {
      darkCount += grid[r][c];
    }
  }
  final total = size * size;
  penalty += ((darkCount * 20 - total * 10).abs() ~/ total) * 10;
  return penalty;
}
