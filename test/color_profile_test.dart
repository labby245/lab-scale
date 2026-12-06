/// Reading and stamping ICC profiles on the bytes of a still.
///
/// Built from synthetic files so it runs everywhere, CI included; the
/// end-to-end route through FFmpeg, Real-ESRGAN and sips lives in
/// pipeline_integration_test.dart.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:labscale/core/color_profile.dart';

/// A minimal ICC profile: a 128-byte header, then a tag table holding only a
/// description, in the v2 `desc` or v4 `mluc` form. [padding] makes it large
/// enough to need several JPEG segments.
Uint8List _icc(
  String name, {
  String space = 'RGB ',
  bool v4 = false,
  int padding = 0,
}) {
  final Uint8List tag;
  if (v4) {
    final text = <int>[
      for (final unit in name.codeUnits) ...[unit >> 8, unit & 0xFF],
    ];
    final t = ByteData(28 + text.length);
    t.buffer.asUint8List().setRange(0, 4, ascii.encode('mluc'));
    t.setUint32(8, 1); // one record
    t.setUint32(12, 12); // record size
    t.buffer.asUint8List().setRange(16, 20, ascii.encode('enUS'));
    t.setUint32(20, text.length);
    t.setUint32(24, 28); // offset from tag start
    t.buffer.asUint8List().setRange(28, 28 + text.length, text);
    tag = t.buffer.asUint8List();
  } else {
    final t = ByteData(12 + name.length + 1);
    t.buffer.asUint8List().setRange(0, 4, ascii.encode('desc'));
    t.setUint32(8, name.length + 1);
    t.buffer.asUint8List().setRange(12, 12 + name.length, ascii.encode(name));
    tag = t.buffer.asUint8List();
  }
  const tagOffset = 128 + 4 + 12;
  final total = tagOffset + tag.length + padding;
  final p = ByteData(total);
  final bytes = p.buffer.asUint8List();
  p.setUint32(0, total);
  bytes.setRange(16, 20, ascii.encode(space));
  bytes.setRange(36, 40, ascii.encode('acsp'));
  p.setUint32(128, 1);
  bytes.setRange(132, 136, ascii.encode('desc'));
  p.setUint32(136, tagOffset);
  p.setUint32(140, tag.length);
  bytes.setRange(tagOffset, tagOffset + tag.length, tag);
  for (var i = tagOffset + tag.length; i < total; i++) {
    bytes[i] = i & 0xFF;
  }
  return bytes;
}

/// A matrix/TRC profile: named [name], with the given primaries and one tone
/// curve tag shared by all three channels, as compact profiles do.
Uint8List _matrixIcc(String name, List<List<double>> xyz, Uint8List curve) {
  final desc = ByteData(12 + name.length + 1);
  desc.buffer.asUint8List().setRange(0, 4, ascii.encode('desc'));
  desc.setUint32(8, name.length + 1);
  desc.buffer.asUint8List().setRange(12, 12 + name.length, ascii.encode(name));
  Uint8List xyzTag(List<double> v) {
    final t = ByteData(20);
    t.buffer.asUint8List().setRange(0, 4, ascii.encode('XYZ '));
    for (var i = 0; i < 3; i++) {
      t.setInt32(8 + i * 4, (v[i] * 65536).round());
    }
    return t.buffer.asUint8List();
  }

  final blobs = <String, Uint8List>{
    'desc': desc.buffer.asUint8List(),
    'rXYZ': xyzTag(xyz[0]),
    'gXYZ': xyzTag(xyz[1]),
    'bXYZ': xyzTag(xyz[2]),
    'rTRC': curve,
  };
  const sigs = ['desc', 'rXYZ', 'gXYZ', 'bXYZ', 'rTRC', 'gTRC', 'bTRC'];
  final tableEnd = 132 + sigs.length * 12;
  final offsets = <String, int>{};
  var at = tableEnd;
  for (final e in blobs.entries) {
    offsets[e.key] = at;
    at += (e.value.length + 3) & ~3;
  }
  offsets['gTRC'] = offsets['rTRC']!;
  offsets['bTRC'] = offsets['rTRC']!;
  final d = ByteData(at);
  final b = d.buffer.asUint8List();
  d.setUint32(0, at);
  b.setRange(16, 20, ascii.encode('RGB '));
  b.setRange(36, 40, ascii.encode('acsp'));
  d.setUint32(128, sigs.length);
  for (var i = 0; i < sigs.length; i++) {
    final sig = sigs[i];
    final key = sig.endsWith('TRC') ? 'rTRC' : sig;
    b.setRange(132 + i * 12, 136 + i * 12, ascii.encode(sig));
    d.setUint32(136 + i * 12, offsets[sig]!);
    d.setUint32(140 + i * 12, blobs[key]!.length);
  }
  for (final e in blobs.entries) {
    b.setRange(offsets[e.key]!, offsets[e.key]! + e.value.length, e.value);
  }
  return b;
}

const _srgbXyz = [
  [0.4361, 0.2225, 0.0139],
  [0.3851, 0.7169, 0.0971],
  [0.1431, 0.0606, 0.7141],
];
const _p3Xyz = [
  [0.5151, 0.2412, -0.0011],
  [0.2919, 0.6922, 0.0419],
  [0.1572, 0.0666, 0.7841],
];

/// sRGB's curve as an ICC v4 `para` type 3.
Uint8List _srgbPara() {
  final t = ByteData(32);
  t.buffer.asUint8List().setRange(0, 4, ascii.encode('para'));
  t.setUint16(8, 3);
  const params = [2.4, 1 / 1.055, 0.055 / 1.055, 1 / 12.92, 0.04045];
  for (var i = 0; i < params.length; i++) {
    t.setInt32(12 + i * 4, (params[i] * 65536).round());
  }
  return t.buffer.asUint8List();
}

/// sRGB's curve as a sampled v2 `curv` table of [n] entries.
Uint8List _srgbCurv(int n) {
  final t = ByteData(12 + n * 2);
  t.buffer.asUint8List().setRange(0, 4, ascii.encode('curv'));
  t.setUint32(8, n);
  for (var i = 0; i < n; i++) {
    final x = i / (n - 1);
    final y = x <= 0.04045 ? x / 12.92 : math.pow((x + 0.055) / 1.055, 2.4);
    t.setUint16(12 + i * 2, (y * 65535).round());
  }
  return t.buffer.asUint8List();
}

/// A plain gamma curve (`curv` with one entry).
Uint8List _gammaCurv(double gamma) {
  final t = ByteData(14);
  t.buffer.asUint8List().setRange(0, 4, ascii.encode('curv'));
  t.setUint32(8, 1);
  t.setUint16(12, (gamma * 256).round());
  return t.buffer.asUint8List();
}

Uint8List _segment(int marker, List<int> payload) => Uint8List.fromList([
      0xFF, marker, (payload.length + 2) >> 8, (payload.length + 2) & 0xFF,
      ...payload,
    ]);

/// SOI, JFIF APP0, Exif APP1, a quantisation table, SOS with some "entropy
/// data" and EOI. Not decodable, but every segment is where a real one is.
Uint8List _jpeg({List<Uint8List> extra = const []}) => Uint8List.fromList([
      0xFF, 0xD8,
      ..._segment(0xE0, [...ascii.encode('JFIF'), 0, 1, 1, 0, 0, 1, 0, 1, 0, 0]),
      ..._segment(0xE1, [...ascii.encode('Exif'), 0, 0, 1, 2, 3]),
      for (final e in extra) ...e,
      ..._segment(0xDB, List.filled(65, 7)),
      ..._segment(0xDA, [1, 1, 0, 0, 63, 0]),
      9, 8, 7, 0xFF, 0x00, 6, // Stuffed 0xFF inside the scan.
      0xFF, 0xD9,
    ]);

Uint8List _pngChunk(String type, List<int> data) {
  final typed = [...ascii.encode(type), ...data];
  final b = ByteData(12 + data.length);
  b.setUint32(0, data.length);
  b.buffer.asUint8List().setRange(4, 8 + data.length, typed);
  b.setUint32(8 + data.length, ColorProfile.crc32(typed));
  return b.buffer.asUint8List();
}

Uint8List _png({List<Uint8List> colour = const []}) => Uint8List.fromList([
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
      ..._pngChunk('IHDR', [0, 0, 0, 1, 0, 0, 0, 1, 8, 2, 0, 0, 0]),
      for (final c in colour) ...c,
      ..._pngChunk('IDAT', zlib.encode([0, 255, 0, 0])),
      ..._pngChunk('IEND', []),
    ]);

/// Chunk types in order, with every CRC checked on the way.
List<String> _pngTypes(Uint8List b) {
  final data = ByteData.sublistView(b);
  final types = <String>[];
  var i = 8;
  while (i < b.length) {
    final length = data.getUint32(i);
    final typed = b.sublist(i + 4, i + 8 + length);
    expect(data.getUint32(i + 8 + length), ColorProfile.crc32(typed),
        reason: 'CRC of ${ascii.decode(typed.sublist(0, 4))}');
    types.add(ascii.decode(typed.sublist(0, 4)));
    i += 12 + length;
  }
  return types;
}

void main() {
  group('IccProfile', () {
    test('reads a v2 description', () {
      final p = IccProfile(_icc('Display P3'));
      expect(p.description, 'Display P3');
      expect(p.isRgb, isTrue);
      expect(p.isSrgb, isFalse);
    });

    test('reads a v4 description', () {
      final p = IccProfile(_icc('sRGB IEC61966-2.1', v4: true));
      expect(p.description, 'sRGB IEC61966-2.1');
      expect(p.isSrgb, isTrue);
    });

    test('knows CMYK from its header', () {
      final p = IccProfile(_icc('U.S. Web Coated (SWOP) v2', space: 'CMYK'));
      expect(p.isCmyk, isTrue);
      expect(p.isRgb, isFalse);
    });

    test('a profile too short to parse has no name, not a crash', () {
      expect(IccProfile(Uint8List(40)).description, isNull);
    });

    test('a truncated mluc name reads as no name, not a crash', () {
      // A v4 description tag only 16 bytes long: its record offset lies past
      // the tag, which used to throw a RangeError out of the pipeline.
      final icc = _icc('Display P3', v4: true);
      final d = ByteData.sublistView(icc);
      d.setUint32(140, 16);
      final cut = icc.sublist(0, d.getUint32(136) + 16);
      final p = IccProfile(cut);
      expect(p.description, isNull);
      expect(p.isSrgb, isFalse);
    });

    test('a description pointing past the end reads as no name', () {
      final icc = _icc('Display P3');
      ByteData.sublistView(icc).setUint32(136, 0x7FFFFFF0);
      expect(IccProfile(icc).description, isNull);
    });

    group('sRGB under another name', () {
      test('a compact "c2"-style profile with a para curve', () {
        expect(IccProfile(_matrixIcc('c2', _srgbXyz, _srgbPara())).isSrgb,
            isTrue);
      });

      test('a sampled 26-entry curv table', () {
        final p = IccProfile(_matrixIcc(
          'IEC 61966-2-1 Default RGB Colour Space - sRGB',
          _srgbXyz,
          _srgbCurv(26),
        ));
        expect(p.isSrgb, isTrue);
      });

      test('P3 primaries with the sRGB curve are not sRGB', () {
        final p = IccProfile(_matrixIcc(
          'Display P3 Gamut with sRGB Transfer',
          _p3Xyz,
          _srgbPara(),
        ));
        expect(p.isSrgb, isFalse);
      });

      test('sRGB primaries with a plain 2.2 gamma are not sRGB', () {
        expect(
          IccProfile(_matrixIcc('Gamma 2.2', _srgbXyz, _gammaCurv(2.2))).isSrgb,
          isFalse,
        );
      });
    });
  });

  test('the CRC matches the one every PNG ends with', () {
    expect(ColorProfile.crc32(ascii.encode('IEND')), 0xAE426082);
  });

  group('JPEG', () {
    test('an untagged JPEG has no profile', () {
      expect(ColorProfile.fromBytes(_jpeg()), isNull);
    });

    test('a profile round-trips and lands after JFIF and Exif', () {
      final icc = _icc('Display P3');
      final out = ColorProfile.withProfile(_jpeg(), IccProfile(icc));
      expect(ColorProfile.fromBytes(out)!.bytes, icc);
      // SOI (2) + APP0 (18) + APP1 (13): the APP2 comes straight after.
      expect(out.sublist(33, 35), [0xFF, 0xE2]);
      // The scan and everything after it is untouched.
      final scan = _jpeg().sublist(_jpeg().length - 18);
      expect(out.sublist(out.length - 18), scan);
    });

    test('a large profile is split across segments and reassembled', () {
      final icc = _icc('Big', padding: 150000);
      final out = ColorProfile.withProfile(_jpeg(), IccProfile(icc));
      expect(ColorProfile.fromBytes(out)!.bytes, icc);
      expect(out.length, _jpeg().length + icc.length + 3 * 18);
    });

    test('an existing profile is replaced, not duplicated', () {
      final old = _icc('Adobe RGB (1998)');
      final first = ColorProfile.withProfile(_jpeg(), IccProfile(old));
      final srgb = _icc('sRGB IEC61966-2.1');
      final out = ColorProfile.withProfile(first, IccProfile(srgb));
      expect(ColorProfile.fromBytes(out)!.description, 'sRGB IEC61966-2.1');
      expect(out.length, _jpeg().length + srgb.length + 18);
    });
  });

  test('a null profile strips JPEG and PNG back to untagged', () {
    final icc = IccProfile(_icc('U.S. Web Coated (SWOP) v2', space: 'CMYK'));
    final jpeg = ColorProfile.withProfile(_jpeg(), icc);
    expect(ColorProfile.withProfile(jpeg, null), _jpeg());
    final png = ColorProfile.withProfile(_png(), icc);
    expect(_pngTypes(ColorProfile.withProfile(png, null)),
        ['IHDR', 'IDAT', 'IEND']);
  });

  group('PNG', () {
    test('a profile round-trips with valid CRCs, right after IHDR', () {
      final icc = _icc('Display P3');
      final out = ColorProfile.withProfile(_png(), IccProfile(icc));
      expect(ColorProfile.fromBytes(out)!.bytes, icc);
      expect(_pngTypes(out), ['IHDR', 'iCCP', 'IDAT', 'IEND']);
    });

    test('conflicting colour chunks go, cICP above all', () {
      // FFmpeg drops the iCCP of a PNG that also has a cICP, which is how a
      // PNG saved by macOS lost its profile even on the Lanczos route.
      final tagged = _png(colour: [
        _pngChunk('gAMA', [0, 0, 0xB1, 0x8F]),
        _pngChunk('cICP', [12, 13, 0, 1]),
        _pngChunk('sRGB', [0]),
      ]);
      final out = ColorProfile.withProfile(
        tagged,
        IccProfile(_icc('sRGB IEC61966-2.1')),
      );
      expect(_pngTypes(out), ['IHDR', 'iCCP', 'IDAT', 'IEND']);
    });
  });

  group('embed on disk', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('labscale_icc_'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('a failed write leaves the result as it was', () async {
      final path = '${dir.path}/out.png';
      File(path).writeAsBytesSync(_png());
      // A folder where the temp file has to go makes the write fail.
      Directory('$path.icc.tmp').createSync();
      await expectLater(
        ColorProfile.embed(path, IccProfile(_icc('P3'))),
        throwsA(isA<FileSystemException>()),
      );
      expect(File(path).readAsBytesSync(), _png());
    });

    test('greyscale is read from the PNG header', () async {
      final grey = _png().sublist(0);
      grey[25] = 0; // colour type 0 (CRC is not checked by the reader)
      File('${dir.path}/g.png').writeAsBytesSync(grey);
      File('${dir.path}/c.png').writeAsBytesSync(_png());
      expect(await ColorProfile.isGreyscale('${dir.path}/g.png'), isTrue);
      expect(await ColorProfile.isGreyscale('${dir.path}/c.png'), isFalse);
      expect(await ColorProfile.isGreyscale('${dir.path}/none.png'), isFalse);
    });
  });

  group('read-only formats', () {
    test('WebP ICCP chunk', () {
      final icc = _icc('Display P3', padding: 1); // odd size: padded chunk
      final body = BytesBuilder()
        ..add(ascii.encode('WEBP'))
        ..add(ascii.encode('VP8X'))
        ..add([10, 0, 0, 0, 0x20, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        ..add(ascii.encode('ICCP'))
        ..add((ByteData(4)..setUint32(0, icc.length, Endian.little))
            .buffer
            .asUint8List())
        ..add(icc)
        ..add([0]);
      final riff = Uint8List.fromList([
        ...ascii.encode('RIFF'),
        ...(ByteData(4)..setUint32(0, body.length, Endian.little))
            .buffer
            .asUint8List(),
        ...body.takeBytes(),
      ]);
      expect(ColorProfile.fromBytes(riff)!.bytes, icc);
    });

    for (final endian in [Endian.little, Endian.big]) {
      test('TIFF tag 34675 (${endian == Endian.little ? 'II' : 'MM'})', () {
        final icc = _icc('ProPhoto RGB');
        final b = ByteData(8 + 2 + 12 + 4 + icc.length);
        final bytes = b.buffer.asUint8List();
        bytes.setRange(0, 2, endian == Endian.little ? [0x49, 0x49] : [0x4D, 0x4D]);
        b.setUint16(2, 42, endian);
        b.setUint32(4, 8, endian);
        b.setUint16(8, 1, endian);
        b.setUint16(10, 34675, endian);
        b.setUint16(12, 7, endian);
        b.setUint32(14, icc.length, endian);
        b.setUint32(18, 26, endian);
        bytes.setRange(26, 26 + icc.length, icc);
        expect(ColorProfile.fromBytes(bytes)!.description, 'ProPhoto RGB');
      });
    }

    test('a truncated file reads as untagged', () {
      final out = ColorProfile.withProfile(_png(), IccProfile(_icc('P3')));
      expect(ColorProfile.fromBytes(out.sublist(0, 40)), isNull);
    });

    test('writing anything but JPEG or PNG is refused', () {
      expect(
        () => ColorProfile.withProfile(
          Uint8List.fromList(ascii.encode('GIF89a......')),
          IccProfile(_icc('P3')),
        ),
        throwsFormatException,
      );
    });
  });
}
