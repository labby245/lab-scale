/// ICC colour profiles on stills: reading them, stamping them on a result,
/// and (on macOS) converting a wide-gamut or CMYK photo to sRGB.
///
/// Real-ESRGAN writes its PNG without the source's profile, so before this a
/// Display P3 photo came out of the AI path untagged. The pixels were still
/// P3, but every viewer, print app and Inkscape then read them as sRGB and
/// printed them dull. Stamping a profile on the result fixes how it is read,
/// and converting to sRGB first makes it read the same everywhere,
/// colour-managed or not.
///
/// Reading and writing are plain Dart on the file bytes, so they behave the
/// same on every platform and never re-encode a JPEG. Conversion needs a real
/// colour engine: ColorSync, through `sips`, which only macOS has. The
/// bundled FFmpeg is built without lcms2 and cannot do it.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

/// An embedded ICC profile.
class IccProfile {
  IccProfile(this.bytes);

  final Uint8List bytes;

  /// The header's data colour space: `RGB`, `CMYK`, `GRAY`… or empty when
  /// the profile is too short to have one.
  String get colorSpace {
    if (bytes.length < 20) return '';
    return ascii.decode(bytes.sublist(16, 20), allowInvalid: true).trim();
  }

  bool get isRgb => colorSpace == 'RGB';
  bool get isCmyk => colorSpace == 'CMYK';
  bool get isGrey => colorSpace == 'GRAY';

  /// The profile's own name, e.g. "Display P3" or "sRGB IEC61966-2.1".
  /// Null when it has none or it cannot be read: a malformed profile must
  /// never fail an upscale that would otherwise succeed.
  late final String? description =
      _guarded<String?>(() => _readDescription(bytes));

  /// True for sRGB under any name. Such a file is already what conversion
  /// would produce, so it is left alone rather than run through a second,
  /// lossy pass.
  ///
  /// The name catches the usual "sRGB IEC61966-2.1" and "sRGB built-in"; it
  /// must *start* with sRGB, because "Display P3 Gamut with sRGB Transfer" is
  /// a wide-gamut profile. Everything else is judged on what the profile
  /// does, which catches compact copies under other names — Facebook's "c2",
  /// "IEC 61966-2-1 Default RGB Colour Space - sRGB".
  late final bool isSrgb =
      (description?.toLowerCase().startsWith('srgb') ?? false) ||
          (_guarded(() => _isSrgbColorimetry(bytes)) ?? false);

  static T? _guarded<T>(T Function() read) {
    try {
      return read();
    } on RangeError {
      return null;
    } on FormatException {
      return null;
    }
  }

  // sRGB's primaries as ICC stores them: XYZ, adapted to the D50 white.
  static const _srgbColorants = {
    'rXYZ': [0.4361, 0.2225, 0.0139],
    'gXYZ': [0.3851, 0.7169, 0.0971],
    'bXYZ': [0.1431, 0.0606, 0.7141],
  };

  /// True when the profile is a matrix/TRC profile with sRGB's primaries and
  /// sRGB's tone curve on every channel. Not true for Display P3 (other
  /// primaries, same curve) nor for Adobe RGB.
  @visibleForTesting
  static bool isSrgbColorimetry(Uint8List icc) =>
      _guarded(() => _isSrgbColorimetry(icc)) ?? false;

  static bool _isSrgbColorimetry(Uint8List icc) {
    final tags = _tagTable(icc);
    final data = ByteData.sublistView(icc);
    for (final MapEntry(key: sig, value: want) in _srgbColorants.entries) {
      final at = tags[sig];
      if (at == null || _type(icc, at) != 'XYZ ') return false;
      for (var c = 0; c < 3; c++) {
        final got = data.getInt32(at + 8 + c * 4) / 65536.0;
        if ((got - want[c]).abs() > 0.003) return false;
      }
    }
    for (final sig in ['rTRC', 'gTRC', 'bTRC']) {
      final at = tags[sig];
      if (at == null) return false;
      for (final x in [0.02, 0.1, 0.25, 0.5, 0.75, 0.95]) {
        final y = _evalCurve(icc, at, x);
        if (y == null) return false;
        final want = x <= 0.04045
            ? x / 12.92
            : math.pow((x + 0.055) / 1.055, 2.4).toDouble();
        if ((y - want).abs() > 0.006) return false;
      }
    }
    return true;
  }

  /// Tag signature → offset of the tag's data.
  static Map<String, int> _tagTable(Uint8List icc) {
    final data = ByteData.sublistView(icc);
    final count = data.getUint32(128);
    if (count > 200) throw const FormatException('Implausible tag count');
    return {
      for (var i = 0; i < count; i++)
        ascii.decode(
          icc.sublist(132 + i * 12, 136 + i * 12),
          allowInvalid: true,
        ): data.getUint32(136 + i * 12),
    };
  }

  static String _type(Uint8List icc, int at) =>
      ascii.decode(icc.sublist(at, at + 4), allowInvalid: true);

  /// A `curv` or `para` tone curve evaluated at [x] (0–1), or null for a
  /// curve type this does not know.
  static double? _evalCurve(Uint8List icc, int at, double x) {
    final data = ByteData.sublistView(icc);
    switch (_type(icc, at)) {
      case 'curv':
        final n = data.getUint32(at + 8);
        if (n == 0) return x;
        if (n == 1) {
          return math.pow(x, data.getUint16(at + 12) / 256.0).toDouble();
        }
        final pos = x * (n - 1);
        final i = pos.floor().clamp(0, n - 2);
        final f = pos - i;
        final a = data.getUint16(at + 12 + i * 2) / 65535.0;
        final b = data.getUint16(at + 14 + i * 2) / 65535.0;
        return a + (b - a) * f;
      case 'para':
        final type = data.getUint16(at + 8);
        const counts = [1, 3, 4, 5, 7];
        if (type >= counts.length) return null;
        final p = [
          for (var k = 0; k < counts[type]; k++)
            data.getInt32(at + 12 + k * 4) / 65536.0,
        ];
        final g = p[0];
        double pw(double v) => v <= 0 ? 0 : math.pow(v, g).toDouble();
        return switch (type) {
          0 => pw(x),
          1 => x >= -p[2] / p[1] ? pw(p[1] * x + p[2]) : 0,
          2 => x >= -p[2] / p[1] ? pw(p[1] * x + p[2]) + p[3] : p[3],
          3 => x >= p[4] ? pw(p[1] * x + p[2]) : p[3] * x,
          _ => x >= p[4] ? pw(p[1] * x + p[2]) + p[5] : p[3] * x + p[6],
        };
    }
    return null;
  }

  static String? _readDescription(Uint8List icc) {
    if (icc.length < 132) return null;
    final data = ByteData.sublistView(icc);
    final count = data.getUint32(128);
    for (var i = 0; i < count; i++) {
      final entry = 132 + i * 12;
      if (entry + 12 > icc.length) return null;
      if (ascii.decode(icc.sublist(entry, entry + 4), allowInvalid: true) !=
          'desc') {
        continue;
      }
      final offset = data.getUint32(entry + 4);
      final size = data.getUint32(entry + 8);
      if (offset + size > icc.length || size < 12) return null;
      final type = ascii.decode(
        icc.sublist(offset, offset + 4),
        allowInvalid: true,
      );
      if (type == 'desc') {
        // ICC v2 textDescriptionType: a count, then 7-bit ASCII with a NUL.
        final length = data.getUint32(offset + 8);
        final start = offset + 12;
        final end = (start + length).clamp(start, offset + size);
        final text = icc.sublist(start, end).takeWhile((b) => b != 0);
        return ascii.decode(text.toList(), allowInvalid: true).trim();
      }
      if (type == 'mluc') {
        // ICC v4 multiLocalizedUnicodeType: records of UTF-16BE strings. The
        // first record is the profile's primary name.
        if (data.getUint32(offset + 8) == 0) return null;
        final length = data.getUint32(offset + 20);
        final start = offset + data.getUint32(offset + 24);
        if (start + length > icc.length) return null;
        final units = <int>[
          for (var j = 0; j + 1 < length; j += 2) data.getUint16(start + j),
        ];
        return String.fromCharCodes(units).replaceAll('\u0000', '').trim();
      }
      return null;
    }
    return null;
  }
}

class ColorProfile {
  ColorProfile._();

  static const _sips = '/usr/bin/sips';
  static const _srgbPath =
      '/System/Library/ColorSync/Profiles/sRGB Profile.icc';

  /// Whether this machine can convert to sRGB: macOS, with `sips` and the
  /// system's own sRGB profile in place.
  static bool get canConvertToSrgb =>
      Platform.isMacOS &&
      File(_sips).existsSync() &&
      File(_srgbPath).existsSync();

  /// The system sRGB profile, stamped on a converted result. Null where
  /// conversion is not available.
  static IccProfile? srgb() {
    try {
      return IccProfile(File(_srgbPath).readAsBytesSync());
    } on FileSystemException {
      return null;
    }
  }

  /// The profile embedded in the image at [path], or null when it carries
  /// none (or cannot be read — an unreadable file fails later, in FFmpeg,
  /// with a far better message than this could give).
  static Future<IccProfile?> read(String path) async {
    try {
      return fromBytes(await File(path).readAsBytes());
    } on FileSystemException {
      return null;
    }
  }

  /// The profile embedded in an encoded JPEG, PNG, WebP or TIFF.
  static IccProfile? fromBytes(Uint8List file) {
    try {
      final icc = switch (_formatOf(file)) {
        _Format.jpeg => _readJpeg(file),
        _Format.png => _readPng(file),
        _Format.webp => _readWebp(file),
        _Format.tiff => _readTiff(file),
        null => null,
      };
      return icc == null || icc.isEmpty ? null : IccProfile(icc);
    } on RangeError {
      return null; // Truncated or malformed: treat as untagged.
    } on FormatException {
      return null;
    }
  }

  /// Rewrites the JPEG or PNG at [path] to carry [profile], replacing any
  /// profile or colour tag it had; a null [profile] only removes them. The
  /// image data is not touched.
  ///
  /// Throws [FileSystemException] or [FormatException]; either way the file
  /// at [path] is left as it was and no temporary file stays behind.
  static Future<void> embed(String path, IccProfile? profile) async {
    final file = File(path);
    final updated = withProfile(await file.readAsBytes(), profile);
    // Through a sibling file, so a failed write never leaves a half-written
    // result where a finished one was.
    final temp = File('$path.icc.tmp');
    try {
      await temp.writeAsBytes(updated, flush: true);
      await temp.rename(path);
    } on FileSystemException {
      try {
        if (temp.existsSync()) temp.deleteSync();
      } on FileSystemException {
        // Locked as well: nothing more can be done from here.
      }
      rethrow;
    }
  }

  /// Whether the JPEG or PNG at [path] stores grey pixels (one channel, or
  /// grey with alpha). False when it is colour or cannot be read.
  static Future<bool> isGreyscale(String path) async {
    try {
      final b = await File(path).readAsBytes();
      switch (_formatOf(b)) {
        case _Format.png:
          // IHDR is always first; its colour type is byte 9 of its data.
          return b.length > 25 && (b[25] == 0 || b[25] == 4);
        case _Format.jpeg:
          int? components;
          _jpegSegments(b, (marker, start, end) {
            final isSof = marker >= 0xC0 &&
                marker <= 0xCF &&
                marker != 0xC4 &&
                marker != 0xC8 &&
                marker != 0xCC;
            if (isSof && start + 9 < end) components ??= b[start + 9];
          });
          return components == 1;
        default:
          return false;
      }
    } on FileSystemException {
      return false;
    } on FormatException {
      return false;
    } on RangeError {
      return false;
    }
  }

  /// [file] with [profile] embedded, or with none when it is null. Throws
  /// [FormatException] for anything but a JPEG or PNG — the only formats
  /// LabScale writes stills as.
  static Uint8List withProfile(Uint8List file, IccProfile? profile) {
    try {
      return switch (_formatOf(file)) {
        _Format.jpeg => _embedJpeg(file, profile?.bytes),
        _Format.png => _embedPng(file, profile?.bytes),
        _ => throw const FormatException('Not a JPEG or PNG'),
      };
    } on RangeError {
      throw const FormatException('Malformed image');
    }
  }

  /// Converts [input] to an sRGB PNG at [output] with ColorSync.
  ///
  /// Only call for a file that carries a non-sRGB profile: one without a
  /// profile is already treated as sRGB and needs nothing. Returns false when
  /// `sips` fails, with its words in [error].
  ///
  /// [track] registers the running `sips` with the job (`JobReporter.track`)
  /// so Cancel can kill it; a large TIFF can take a while to convert.
  static Future<({bool ok, String error})> convertToSrgb(
    String input,
    String output, {
    Process Function(Process)? track,
  }) async {
    final started = await Process.start(_sips, [
      '-s', 'format', 'png',
      '-m', _srgbPath,
      input,
      '--out', output,
    ]);
    final process = track?.call(started) ?? started;
    final stderr = process.stderr.transform(utf8.decoder).join();
    await process.stdout.drain<void>();
    final exitCode = await process.exitCode;
    final ok = exitCode == 0 && File(output).existsSync();
    return (ok: ok, error: (await stderr).trim());
  }

  // ── Formats ───────────────────────────────────────────────────────────────

  static _Format? _formatOf(Uint8List b) {
    if (b.length >= 3 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF) {
      return _Format.jpeg;
    }
    if (b.length >= 8 && _matches(b, 0, _pngSignature)) return _Format.png;
    if (b.length >= 12 &&
        _matches(b, 0, ascii.encode('RIFF')) &&
        _matches(b, 8, ascii.encode('WEBP'))) {
      return _Format.webp;
    }
    if (b.length >= 8 &&
        ((b[0] == 0x49 && b[1] == 0x49 && b[2] == 42 && b[3] == 0) ||
            (b[0] == 0x4D && b[1] == 0x4D && b[2] == 0 && b[3] == 42))) {
      return _Format.tiff;
    }
    return null;
  }

  static bool _matches(Uint8List b, int at, List<int> pattern) {
    if (at + pattern.length > b.length) return false;
    for (var i = 0; i < pattern.length; i++) {
      if (b[at + i] != pattern[i]) return false;
    }
    return true;
  }

  // ── JPEG ──────────────────────────────────────────────────────────────────

  static final _iccMarker = ascii.encode('ICC_PROFILE\u0000');

  /// Payload room in one APP2 segment: 65535 minus the length field (2), the
  /// signature (12) and the sequence and count bytes (2).
  static const _jpegChunk = 65519;

  /// Walks the segments before the image data, calling [visit] with each
  /// marker, the segment's start (at its 0xFF) and its end.
  static void _jpegSegments(
    Uint8List b,
    void Function(int marker, int start, int end) visit,
  ) {
    var i = 2;
    while (i + 4 <= b.length) {
      if (b[i] != 0xFF) throw const FormatException('Lost JPEG sync');
      final marker = b[i + 1];
      if (marker == 0xFF) {
        i++; // Fill byte.
        continue;
      }
      if (marker == 0xDA || marker == 0xD9) return; // Image data follows.
      if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) {
        i += 2;
        continue;
      }
      final length = (b[i + 2] << 8) | b[i + 3];
      final end = i + 2 + length;
      if (length < 2 || end > b.length) {
        throw const FormatException('Truncated JPEG segment');
      }
      visit(marker, i, end);
      i = end;
    }
  }

  static bool _isIccSegment(Uint8List b, int marker, int start) =>
      marker == 0xE2 && _matches(b, start + 4, _iccMarker);

  static Uint8List? _readJpeg(Uint8List b) {
    final parts = <int, Uint8List>{};
    _jpegSegments(b, (marker, start, end) {
      if (!_isIccSegment(b, marker, start)) return;
      final seq = b[start + 16];
      parts[seq] = b.sublist(start + 18, end);
    });
    if (parts.isEmpty) return null;
    final keys = parts.keys.toList()..sort();
    final out = BytesBuilder(copy: false);
    for (final k in keys) {
      out.add(parts[k]!);
    }
    return out.takeBytes();
  }

  static Uint8List _embedJpeg(Uint8List b, Uint8List? icc) {
    // Old profile segments go; the new ones sit after any leading APP0
    // (JFIF must stay first) and APP1 (Exif), where readers look for them.
    final drop = <(int, int)>[];
    var insertAt = 2;
    var leading = true;
    _jpegSegments(b, (marker, start, end) {
      if (_isIccSegment(b, marker, start)) {
        drop.add((start, end));
        return;
      }
      if (leading && (marker == 0xE0 || marker == 0xE1)) {
        insertAt = end;
      } else {
        leading = false;
      }
    });

    icc ??= Uint8List(0);
    final total = (icc.length + _jpegChunk - 1) ~/ _jpegChunk;
    if (total > 255) throw const FormatException('ICC profile too large');
    final segments = BytesBuilder(copy: false);
    for (var n = 0; n < total; n++) {
      final chunk = icc.sublist(
        n * _jpegChunk,
        ((n + 1) * _jpegChunk).clamp(0, icc.length),
      );
      final length = 2 + _iccMarker.length + 2 + chunk.length;
      segments
        ..add([0xFF, 0xE2, length >> 8, length & 0xFF])
        ..add(_iccMarker)
        ..add([n + 1, total])
        ..add(chunk);
    }

    final out = BytesBuilder(copy: false);
    var pos = 0;
    void copyUntil(int end) {
      // Skips any dropped segment that lies in [pos, end).
      for (final (s, e) in drop) {
        if (s >= pos && s < end) {
          out.add(Uint8List.sublistView(b, pos, s));
          pos = e;
        }
      }
      if (end > pos) out.add(Uint8List.sublistView(b, pos, end));
      pos = end > pos ? end : pos;
    }

    copyUntil(insertAt);
    out.add(segments.takeBytes());
    copyUntil(b.length);
    return out.takeBytes();
  }

  // ── PNG ───────────────────────────────────────────────────────────────────

  static const _pngSignature = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];

  /// Colour chunks a new iCCP replaces. cICP in particular wins over iCCP in
  /// readers that know it (FFmpeg drops the profile when both are present),
  /// and sRGB must never sit beside an iCCP.
  static const _colorChunks = {'iCCP', 'sRGB', 'cICP', 'gAMA', 'cHRM'};

  static Iterable<({String type, int start, int end, int dataStart})>
  _pngChunks(Uint8List b) sync* {
    final data = ByteData.sublistView(b);
    var i = 8;
    while (i + 12 <= b.length) {
      final length = data.getUint32(i);
      final type = ascii.decode(b.sublist(i + 4, i + 8), allowInvalid: true);
      final end = i + 12 + length;
      if (end > b.length) throw const FormatException('Truncated PNG chunk');
      yield (type: type, start: i, end: end, dataStart: i + 8);
      if (type == 'IEND') return;
      i = end;
    }
  }

  static Uint8List? _readPng(Uint8List b) {
    for (final c in _pngChunks(b)) {
      if (c.type == 'IDAT') return null; // iCCP must precede the image data.
      if (c.type != 'iCCP') continue;
      final body = Uint8List.sublistView(b, c.dataStart, c.end - 4);
      final nul = body.indexOf(0);
      if (nul < 0 || nul + 2 > body.length) return null;
      // Name, NUL, compression method (always 0 = zlib), then the profile.
      return Uint8List.fromList(
        zlib.decode(Uint8List.sublistView(body, nul + 2)),
      );
    }
    return null;
  }

  static Uint8List _embedPng(Uint8List b, Uint8List? icc) {
    final Uint8List? chunk;
    if (icc == null) {
      chunk = null;
    } else {
      final body = BytesBuilder(copy: false)
        ..add(ascii.encode('ICC Profile'))
        ..add([0, 0])
        ..add(zlib.encode(icc));
      chunk = _pngChunk('iCCP', body.takeBytes());
    }

    final out = BytesBuilder(copy: false)..add(_pngSignature);
    for (final c in _pngChunks(b)) {
      if (_colorChunks.contains(c.type)) continue;
      out.add(Uint8List.sublistView(b, c.start, c.end));
      if (c.type == 'IHDR' && chunk != null) out.add(chunk);
    }
    return out.takeBytes();
  }

  static Uint8List _pngChunk(String type, Uint8List data) {
    final typed = Uint8List.fromList([...ascii.encode(type), ...data]);
    final out = ByteData(12 + data.length);
    out.setUint32(0, data.length);
    final bytes = out.buffer.asUint8List()..setRange(4, 8 + data.length, typed);
    out.setUint32(8 + data.length, crc32(typed));
    return bytes;
  }

  static final List<int> _crcTable = List<int>.generate(256, (n) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
    }
    return c;
  });

  /// The CRC-32 PNG chunks carry.
  @visibleForTesting
  static int crc32(List<int> bytes) {
    var c = 0xFFFFFFFF;
    for (final b in bytes) {
      c = _crcTable[(c ^ b) & 0xFF] ^ (c >> 8);
    }
    return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF;
  }

  // ── WebP and TIFF (read only: LabScale never writes them) ─────────────────

  static Uint8List? _readWebp(Uint8List b) {
    final data = ByteData.sublistView(b);
    var i = 12;
    while (i + 8 <= b.length) {
      final type = ascii.decode(b.sublist(i, i + 4), allowInvalid: true);
      final size = data.getUint32(i + 4, Endian.little);
      if (type == 'ICCP') return b.sublist(i + 8, i + 8 + size);
      i += 8 + size + (size & 1);
    }
    return null;
  }

  static Uint8List? _readTiff(Uint8List b) {
    final data = ByteData.sublistView(b);
    final endian = b[0] == 0x49 ? Endian.little : Endian.big;
    final ifd = data.getUint32(4, endian);
    final count = data.getUint16(ifd, endian);
    for (var n = 0; n < count; n++) {
      final entry = ifd + 2 + n * 12;
      if (data.getUint16(entry, endian) != 34675) continue; // InterColorProfile
      final length = data.getUint32(entry + 4, endian);
      final offset = length <= 4
          ? entry + 8
          : data.getUint32(entry + 8, endian);
      return b.sublist(offset, offset + length);
    }
    return null;
  }
}

enum _Format { jpeg, png, webp, tiff }
