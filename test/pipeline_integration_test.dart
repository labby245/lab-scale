/// End-to-end pipeline tests against the real binaries in ./bin.
///
/// Each group skips itself when the tool it needs is not installed, so the
/// suite still passes on a machine that has only fetched some of them.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:labscale/core/binaries.dart';
import 'package:labscale/core/color_profile.dart';
import 'package:labscale/core/ffmpeg_runner.dart';
import 'package:labscale/core/job_log.dart';
import 'package:labscale/core/pipeline.dart';
import 'package:labscale/models/media_file.dart';
import 'package:labscale/models/process_options.dart';
import 'package:path/path.dart' as p;

/// Small enough that even the CPU fallback finishes quickly.
const _clipWidth = 160;
const _clipHeight = 120;
const _clipFps = 10;
const _clipSeconds = 1;

/// Everything here shells out to ffmpeg. Without it there is nothing to test,
/// so the whole file opts out rather than reporting failures on a checkout
/// where `tools/fetch_binaries` has not been run yet.
final String? _noFfmpeg = Binaries.isAvailable(Tool.ffmpeg)
    ? null
    : 'ffmpeg tidak terpasang — jalankan tools/fetch_binaries';

/// The macOS system profiles the sRGB conversion is tested against.
const _displayP3 = '/System/Library/ColorSync/Profiles/Display P3.icc';
final String? _noColorSync =
    ColorProfile.canConvertToSrgb && File(_displayP3).existsSync()
        ? null
        : 'butuh macOS (sips + profil ColorSync)';

/// A stand-in RGB profile named [name]: enough for LabScale to read and
/// carry, which is all the platform-independent tests need.
IccProfile _fakeRgbProfile(String name, {String space = 'RGB '}) {
  const tagOffset = 144;
  final total = tagOffset + 12 + name.length + 1;
  final d = ByteData(total);
  final b = d.buffer.asUint8List();
  d.setUint32(0, total);
  b.setRange(16, 20, ascii.encode(space));
  b.setRange(36, 40, ascii.encode('acsp'));
  d.setUint32(128, 1);
  b.setRange(132, 136, ascii.encode('desc'));
  d.setUint32(136, tagOffset);
  d.setUint32(140, total - tagOffset);
  b.setRange(tagOffset, tagOffset + 4, ascii.encode('desc'));
  d.setUint32(tagOffset + 8, name.length + 1);
  b.setRange(tagOffset + 12, tagOffset + 12 + name.length, ascii.encode(name));
  return IccProfile(b);
}

void main() {
  late Directory workspace;
  late String outputDir;
  late String tempDir;

  setUpAll(() {
    workspace = Directory.systemTemp.createTempSync('labscale_it_');
    outputDir = p.join(workspace.path, 'out');
    tempDir = p.join(workspace.path, 'tmp');
    Directory(outputDir).createSync(recursive: true);
    Directory(tempDir).createSync(recursive: true);
  });

  tearDownAll(() {
    try {
      workspace.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows sometimes still holds a handle; the temp dir is disposable.
    }
  });

  /// Synthesises a test clip with ffmpeg's `testsrc2` generator.
  Future<MediaFile> makeClip(String name) async {
    final path = p.join(workspace.path, name);
    final result = await Process.run(Binaries.require(Tool.ffmpeg), [
      '-y', '-hide_banner', '-loglevel', 'error',
      '-f', 'lavfi',
      '-i', 'testsrc2=size=${_clipWidth}x$_clipHeight:rate=$_clipFps'
          ':duration=$_clipSeconds',
      '-pix_fmt', 'yuv420p',
      path,
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    return MediaFile.tryFrom(path)!;
  }

  /// A clip carrying a `rotation=90` display matrix, like a phone recording.
  ///
  /// ffprobe reports the *stored* dimensions for these while ffmpeg
  /// autorotates on extraction, so the two disagree — the trap the frames path
  /// has to survive.
  Future<MediaFile> makeRotatedClip(String name) async {
    final flat = await makeClip('flat_$name');
    final path = p.join(workspace.path, name);
    final result = await Process.run(Binaries.require(Tool.ffmpeg), [
      '-y', '-hide_banner', '-loglevel', 'error',
      '-display_rotation', '90',
      '-i', flat.path,
      '-c', 'copy',
      path,
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    return MediaFile.tryFrom(path)!;
  }

  Future<MediaFile> makeStill(String name) async {
    final path = p.join(workspace.path, name);
    final result = await Process.run(Binaries.require(Tool.ffmpeg), [
      '-y', '-hide_banner', '-loglevel', 'error',
      '-f', 'lavfi',
      '-i', 'testsrc2=size=${_clipWidth}x$_clipHeight',
      '-frames:v', '1',
      path,
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    return MediaFile.tryFrom(path)!;
  }

  Future<JobResult> run(
    MediaFile file,
    ProcessOptions options, {
    List<String>? log,
  }) async {
    final pipeline = Pipeline(outputDir: outputDir, tempDir: tempDir);
    final reporter = JobReporter();
    final result = await pipeline.process(
      file: file,
      rawOptions: options,
      reporter: reporter,
    );
    log?.addAll(reporter.history);
    await reporter.close();
    return result;
  }

  /// A one-channel grey PNG, the only grey still FFmpeg keeps grey.
  Future<MediaFile> makeGreyStill(String name) async {
    final path = p.join(workspace.path, name);
    final result = await Process.run(Binaries.require(Tool.ffmpeg), [
      '-y', '-hide_banner', '-loglevel', 'error',
      '-f', 'lavfi',
      '-i', 'testsrc2=size=${_clipWidth}x$_clipHeight',
      '-frames:v', '1',
      '-pix_fmt', 'gray',
      path,
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    return MediaFile.tryFrom(path)!;
  }

  /// A JPEG whose EXIF says "rotate 90° clockwise to display", as a phone
  /// writes for a portrait shot: the stored pixels are landscape.
  Future<MediaFile> makeRotatedPhoto(String name) async {
    final still = await makeStill(name);
    final bytes = File(still.path).readAsBytesSync();
    final tiff = [
      0x4D, 0x4D, 0, 42, 0, 0, 0, 8, // big-endian TIFF, IFD at 8
      0, 1, // one entry
      0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, 6, 0, 0, // Orientation = 6
      0, 0, 0, 0, // no next IFD
    ];
    final payload = [...ascii.encode('Exif'), 0, 0, ...tiff];
    final app1 = [
      0xFF, 0xE1, (payload.length + 2) >> 8, (payload.length + 2) & 0xFF,
      ...payload,
    ];
    // After JFIF's APP0 when there is one, which must stay first.
    var at = 2;
    if (bytes[2] == 0xFF && bytes[3] == 0xE0) {
      at = 4 + ((bytes[4] << 8) | bytes[5]);
    }
    File(still.path).writeAsBytesSync([
      ...bytes.sublist(0, at),
      ...app1,
      ...bytes.sublist(at),
    ]);
    return still;
  }

  /// A still carrying [profile], as a photo from a phone or Canva would.
  Future<MediaFile> makeTaggedStill(String name, IccProfile profile) async {
    final still = await makeStill(name);
    await ColorProfile.embed(still.path, profile);
    return still;
  }

  /// Mean absolute difference between two images' RGB, 0–255.
  Future<double> meanDifference(String a, String b) async {
    Future<Uint8List> raw(String path) async {
      final r = await Process.run(
        Binaries.require(Tool.ffmpeg),
        ['-v', 'error', '-i', path, '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-'],
        stdoutEncoding: null,
      );
      return Uint8List.fromList(r.stdout as List<int>);
    }

    final x = await raw(a);
    final y = await raw(b);
    expect(x.length, y.length);
    var sum = 0;
    for (var i = 0; i < x.length; i++) {
      sum += (x[i] - y[i]).abs();
    }
    return sum / x.length;
  }

  const lanczos2x = ProcessOptions(
    upscale: true,
    upscaleModel: UpscaleModel.lanczos,
    upscaleScale: 2,
    sharpness: 0,
  );
  const ai2x = ProcessOptions(
    upscale: true,
    upscaleModel: UpscaleModel.realesrganX4Plus,
    upscaleScale: 2,
    sharpness: 0,
  );

  group('binary discovery', () {
    test('ffmpeg and ffprobe resolve to real files', () {
      final ffmpeg = Binaries.resolve(Tool.ffmpeg);
      final ffprobe = Binaries.resolve(Tool.ffprobe);
      expect(ffmpeg, isNotNull, reason: 'jalankan tools/fetch_binaries');
      expect(File(ffmpeg!).existsSync(), isTrue);
      expect(ffprobe, isNotNull);
      expect(File(ffprobe!).existsSync(), isTrue);
    });

    test('RIFE never borrows the Real-ESRGAN models folder', () {
      // Both tools unpack into the same bin/, so a shared lookup would hand
      // RIFE the `models/` directory that belongs to Real-ESRGAN.
      final rifeModels = Binaries.modelsDir(Tool.rife);
      if (rifeModels == null) return;
      expect(p.basename(rifeModels), isNot('models'));
      expect(p.basename(rifeModels), startsWith('rife'));
    });

    test('every reported encoder actually opens', () async {
      final support = await FfmpegRunner.encoders();
      // libx264 is always compiled into the builds we ship.
      expect(support.has('libx264'), isTrue);

      final selected = await FfmpegRunner.selectEncoder(VideoCodec.h264);
      final ffmpeg = Binaries.require(Tool.ffmpeg);
      final probe = await Process.run(ffmpeg, [
        '-hide_banner', '-loglevel', 'error', '-nostats',
        '-f', 'lavfi', '-i', 'nullsrc=s=256x256:d=1',
        '-c:v', selected.name, '-frames:v', '1', '-f', 'null', '-',
      ]);
      expect(
        probe.exitCode,
        0,
        reason: 'encoder terpilih "${selected.name}" gagal dibuka: '
            '${probe.stderr}',
      );
    }, timeout: const Timeout(Duration(minutes: 2)));
  }, skip: _noFfmpeg);

  group('video — direct FFmpeg path', () {
    test('lanczos 2x doubles the output dimensions', () async {
      final clip = await makeClip('src_direct.mp4');
      final result = await run(
        clip,
        const ProcessOptions(
          upscale: true,
          upscaleModel: UpscaleModel.lanczos,
          upscaleScale: 2,
          sharpness: 0.3,
          quality: Quality.fast,
        ),
      );

      expect(result.error, isNull);
      expect(File(result.outputPath).existsSync(), isTrue);

      final info = await FfmpegRunner.probe(result.outputPath);
      expect(info.width, _clipWidth * 2);
      expect(info.height, _clipHeight * 2);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('fps boost via minterpolate reaches the target rate', () async {
      final clip = await makeClip('src_fps.mp4');
      final result = await run(
        clip,
        const ProcessOptions(
          fpsBoost: true,
          interpEngine: InterpEngine.ffmpeg,
          quality: Quality.fast,
        ),
      );

      expect(result.error, isNull);
      final info = await FfmpegRunner.probe(result.outputPath);
      expect(info.fps, closeTo(kTargetFps.toDouble(), 0.5));
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('same-name sources do not overwrite each other', () async {
      // Regression: a recursive folder pick routinely holds several files with
      // the same basename, which used to collapse onto one output path while
      // every job still reported success.
      final first = await makeClip('dup.mp4');
      final a = await run(first, const ProcessOptions(
        upscale: true, upscaleScale: 2, quality: Quality.fast,
      ));
      final b = await run(first, const ProcessOptions(
        upscale: true, upscaleScale: 2, quality: Quality.fast,
      ));

      expect(a.error, isNull);
      expect(b.error, isNull);
      expect(a.outputPath, isNot(b.outputPath));
      expect(File(a.outputPath).existsSync(), isTrue);
      expect(File(b.outputPath).existsSync(), isTrue);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('fps-boost-only output is not silently sharpened', () async {
      // Name deliberately free of the substring being asserted on.
      final clip = await makeClip('plainboost.mp4');
      final result = await run(
        clip,
        // A high slider value that must be ignored because upscale is off.
        const ProcessOptions(
          fpsBoost: true,
          interpEngine: InterpEngine.ffmpeg,
          sharpness: 0.9,
          quality: Quality.fast,
        ),
      );
      expect(result.error, isNull);
      expect(p.basename(result.outputPath), isNot(contains('sharp')));
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('output filename carries the operation suffix', () async {
      final clip = await makeClip('src_suffix.mp4');
      final result = await run(
        clip,
        const ProcessOptions(
          upscale: true,
          upscaleScale: 2,
          sharpness: 0.3,
          quality: Quality.fast,
        ),
      );
      expect(result.error, isNull);
      expect(p.basename(result.outputPath), 'src_suffix_lanczos-2x_sharp30.mp4');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }, skip: _noFfmpeg);

  group('image', () {
    test('lanczos 4x scales a still', () async {
      final still = await makeStill('photo.png');
      final result = await run(
        still,
        const ProcessOptions(
          upscale: true,
          upscaleModel: UpscaleModel.lanczos,
          upscaleScale: 4,
          sharpness: 0.2,
        ),
      );

      expect(result.error, isNull);
      final info = await FfmpegRunner.probe(result.outputPath);
      expect(info.width, _clipWidth * 4);
      expect(info.height, _clipHeight * 4);
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('a photo with only fps boost reports a clear error', () async {
      final still = await makeStill('photo_noop.png');
      final result = await run(still, const ProcessOptions(fpsBoost: true));
      expect(result.isSuccess, isFalse);
      expect(result.error, contains('foto'));
    });
  }, skip: _noFfmpeg);

  group('video — Real-ESRGAN frame path', () {
    test('AI upscale 2x produces a correctly sized clip', () async {
      final clip = await makeClip('src_esrgan.mp4');
      final result = await run(
        clip,
        const ProcessOptions(
          upscale: true,
          upscaleModel: UpscaleModel.realesrganX4Plus,
          upscaleScale: 2,
          sharpness: 0.3,
          quality: Quality.fast,
        ),
      );

      expect(result.error, isNull);
      final info = await FfmpegRunner.probe(result.outputPath);
      expect(info.width, _clipWidth * 2);
      expect(info.height, _clipHeight * 2);
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('a rotated clip keeps its shape through the resize', () async {
      // ffprobe reports the stored dimensions while ffmpeg autorotates on
      // extraction, so scaling to probe's numbers turns a portrait clip into
      // a squashed landscape one. Only bites on the post-resize path — which
      // 2x on a 4x-only model now always takes.
      final clip = await makeRotatedClip('src_rotated.mp4');
      final result = await run(
        clip,
        const ProcessOptions(
          upscale: true,
          upscaleModel: UpscaleModel.realesrganX4Plus,
          upscaleScale: 2,
          quality: Quality.fast,
        ),
      );

      expect(result.error, isNull);
      final info = await FfmpegRunner.probe(result.outputPath);
      // The visible frame is portrait: the stored size transposed, doubled.
      expect(info.width, _clipHeight * 2);
      expect(info.height, _clipWidth * 2);
    }, timeout: const Timeout(Duration(minutes: 10)));
  }, skip: _noFfmpeg ?? (Binaries.isAvailable(Tool.realesrgan)
      ? false
      : 'realesrgan-ncnn-vulkan tidak terpasang di bin/'));

  group('image — Real-ESRGAN', () {
    test('a phone photo shot upright comes out upright', () async {
      // Real-ESRGAN ignores EXIF orientation, so this used to come back on
      // its side, and the 2x resize (on a 4x-only model) squashed it too.
      final photo = await makeRotatedPhoto('portrait.jpg');
      final lanczos = await run(photo, lanczos2x);
      final ai = await run(photo, ai2x);
      expect(lanczos.error, isNull);
      expect(ai.error, isNull);

      final want = await FfmpegRunner.probe(lanczos.outputPath);
      final got = await FfmpegRunner.probe(ai.outputPath);
      // The visible photo is portrait: the stored size transposed, doubled.
      expect(want.width, _clipHeight * 2);
      expect(want.height, _clipWidth * 2);
      expect((got.width, got.height), (want.width, want.height));
    }, timeout: const Timeout(Duration(minutes: 5)));

    for (final ext in ['tiff', 'bmp']) {
      test('a .$ext still upscales (the upscaler cannot read it)', () async {
        final still = await makeStill('ai_source.$ext');
        final result = await run(still, ai2x);
        expect(result.error, isNull);
        final info = await FfmpegRunner.probe(result.outputPath);
        expect(info.width, _clipWidth * 2);
        expect(info.height, _clipHeight * 2);
      }, timeout: const Timeout(Duration(minutes: 5)));
    }
  }, skip: _noFfmpeg ?? (Binaries.isAvailable(Tool.realesrgan)
      ? false
      : 'realesrgan-ncnn-vulkan tidak terpasang di bin/'));

  group('image — Photo on realplksr (macOS build)', () {
    test('realplksr upscales a still 4x', () async {
      // Runs only with LabScale's own Real-ESRGAN build: the 2022 binary has
      // no GridSample layer and fails on this model.
      final still = await makeStill('photo_plksr.png');
      final result = await run(
        still,
        const ProcessOptions(
          upscale: true,
          upscaleModel: UpscaleModel.realplksr,
          upscaleScale: 4,
          sharpness: 0.3,
        ),
      );

      expect(result.error, isNull);
      final info = await FfmpegRunner.probe(result.outputPath);
      expect(info.width, _clipWidth * 4);
      expect(info.height, _clipHeight * 4);
      expect(p.basename(result.outputPath), contains('_plksr-real-4x'));
    }, timeout: const Timeout(Duration(minutes: 5)));
  }, skip: _noFfmpeg ?? (Binaries.isAvailable(Tool.realesrgan) &&
          Binaries.hasEsrganModel(UpscaleModel.realplksr.ncnnName!)
      ? false
      : 'realplksr belum ada di bin/ — jalankan tools/fetch_binaries.sh'));

  /// A red still whose left half has the given [alpha], over hidden black.
  Future<MediaFile> makeAlphaStill(String name, {required double alpha}) async {
    final path = p.join(workspace.path, name);
    final result = await Process.run(Binaries.require(Tool.ffmpeg), [
      '-y', '-hide_banner', '-loglevel', 'error',
      '-f', 'lavfi',
      '-i',
      'color=red:s=${_clipWidth}x$_clipHeight,format=rgba,'
          'drawbox=x=0:y=0:w=iw/2:h=ih:c=black@$alpha:t=fill:replace=1',
      '-frames:v', '1',
      path,
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    return MediaFile.tryFrom(path)!;
  }

  /// The colour at the centre of an image's left half.
  Future<List<int>> leftColour(String path) async {
    final r = await Process.run(
      Binaries.require(Tool.ffmpeg),
      [
        '-v', 'error', '-i', path,
        '-vf', 'crop=2:2:iw/4:ih/2,scale=1:1',
        '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-',
      ],
      stdoutEncoding: null,
    );
    return r.stdout as List<int>;
  }

  /// The format by content, not by name.
  bool isJpegFile(String path) {
    final b = File(path).readAsBytesSync();
    return b[0] == 0xFF && b[1] == 0xD8;
  }

  group('image format', () {
    test('automatic on Lanczos follows the source', () async {
      for (final ext in ['jpg', 'png']) {
        final result = await run(await makeStill('follow.$ext'), lanczos2x);
        expect(result.error, isNull);
        expect(p.extension(result.outputPath), '.$ext');
        expect(isJpegFile(result.outputPath), ext == 'jpg');
      }
    });

    test('a chosen format wins over the source, at any quality', () async {
      for (final quality in Quality.values) {
        final png = await run(
          await makeStill('force_a.jpg'),
          lanczos2x.copyWith(imageFormat: ImageFormat.png, quality: quality),
        );
        final jpg = await run(
          await makeStill('force_b.png'),
          lanczos2x.copyWith(imageFormat: ImageFormat.jpeg, quality: quality),
        );
        expect(png.error, isNull);
        expect(jpg.error, isNull);
        expect(p.extension(png.outputPath), '.png');
        expect(isJpegFile(png.outputPath), isFalse);
        expect(p.extension(jpg.outputPath), '.jpg');
        expect(isJpegFile(jpg.outputPath), isTrue);
      }
    });

    test('Ultra JPEG keeps more than Best', () async {
      final still = await makeStill('ultra.png');
      Future<int> size(Quality q) async {
        final r = await run(
          still,
          lanczos2x.copyWith(imageFormat: ImageFormat.jpeg, quality: q),
        );
        return File(r.outputPath).lengthSync();
      }

      expect(await size(Quality.ultra), greaterThan(await size(Quality.best)));
    });

    test('transparency is judged by pixels, not by the alpha channel',
        () async {
      final reporter = JobReporter();
      Future<bool> check(MediaFile f) =>
          FfmpegRunner.hasTransparency(f.path, reporter: reporter);
      expect(await check(await makeAlphaStill('o.png', alpha: 1)), isFalse);
      expect(await check(await makeAlphaStill('h.png', alpha: 0.5)), isTrue);
      expect(await check(await makeAlphaStill('t.png', alpha: 0)), isTrue);
      expect(await check(await makeStill('j.jpg')), isFalse);
      await reporter.close();
    });

    test('forced JPEG puts transparent areas on white', () async {
      final log = <String>[];
      final result = await run(
        await makeAlphaStill('white.png', alpha: 0),
        lanczos2x.copyWith(imageFormat: ImageFormat.jpeg),
        log: log,
      );
      expect(result.error, isNull);
      expect(isJpegFile(result.outputPath), isTrue);
      expect(await leftColour(result.outputPath), everyElement(greaterThan(250)));
      expect(log.join('\n'), contains('jadi putih'));
    });

    test('a result too large for JPEG is saved as PNG', () async {
      final path = p.join(workspace.path, 'wide.png');
      final made = await Process.run(Binaries.require(Tool.ffmpeg), [
        '-v', 'error', '-y', '-f', 'lavfi', '-i', 'color=red:s=33000x16',
        '-frames:v', '1', path,
      ]);
      expect(made.exitCode, 0, reason: made.stderr.toString());
      final result = await run(
        MediaFile.tryFrom(path)!,
        lanczos2x.copyWith(imageFormat: ImageFormat.jpeg),
      );
      expect(result.error, isNull);
      expect(p.extension(result.outputPath), '.png');
      expect((await FfmpegRunner.probe(result.outputPath)).width, 66000);
    });
  }, skip: _noFfmpeg);

  group('image format — Real-ESRGAN', () {
    test('a photo becomes JPEG, a transparent one stays PNG', () async {
      final photo = await run(await makeStill('auto_photo.png'), ai2x);
      expect(photo.error, isNull);
      expect(p.extension(photo.outputPath), '.jpg');
      expect(isJpegFile(photo.outputPath), isTrue);

      final cutout = await makeAlphaStill('auto_cutout.png', alpha: 0);
      final kept = await run(cutout, ai2x);
      expect(kept.error, isNull);
      expect(p.extension(kept.outputPath), '.png');
      final reporter = JobReporter();
      expect(
        await FfmpegRunner.hasTransparency(kept.outputPath, reporter: reporter),
        isTrue,
      );
      await reporter.close();

      final forced = await run(
        cutout,
        ai2x.copyWith(imageFormat: ImageFormat.jpeg),
      );
      expect(forced.error, isNull);
      expect(isJpegFile(forced.outputPath), isTrue);
      expect(await leftColour(forced.outputPath), everyElement(greaterThan(250)));
    }, timeout: const Timeout(Duration(minutes: 5)));
  }, skip: _noFfmpeg ?? (Binaries.isAvailable(Tool.realesrgan)
      ? false
      : 'realesrgan-ncnn-vulkan tidak terpasang di bin/'));

  group('colour profile — every platform', () {
    test('lanczos carries the source profile when not converting', () async {
      final profile = _fakeRgbProfile('Test Wide Gamut');
      for (final ext in ['jpg', 'png']) {
        final still = await makeTaggedStill('wide_keep.$ext', profile);
        final result = await run(
          still,
          lanczos2x.copyWith(
            convertToSrgb: false,
            imageFormat: ext == 'png' ? ImageFormat.png : ImageFormat.jpeg,
          ),
        );
        expect(result.error, isNull);
        final out = await ColorProfile.read(result.outputPath);
        expect(out?.bytes, profile.bytes, reason: ext);
      }
    });

    test('a CMYK profile never ends up on the RGB result', () async {
      // FFmpeg passes a JPEG's profile through whatever it is, and a CMYK
      // profile on RGB pixels makes a broken file, not just an unlabelled one.
      final cmyk = _fakeRgbProfile('Test CMYK', space: 'CMYK');
      final still = await makeTaggedStill('cmyk_keep.jpg', cmyk);
      final result = await run(
        still,
        lanczos2x.copyWith(convertToSrgb: false),
      );
      expect(result.error, isNull);
      expect(await ColorProfile.read(result.outputPath), isNull);
    });

    test('a grey profile stays on a grey result, and only there', () async {
      final grey = _fakeRgbProfile('Test Dot Gain 20%', space: 'GRAY');
      final still = await makeGreyStill('grey.png');
      await ColorProfile.embed(still.path, grey);

      // Lanczos to PNG keeps the pixels grey, so the profile still fits.
      final png = await run(
        still,
        lanczos2x.copyWith(imageFormat: ImageFormat.png),
      );
      expect(png.error, isNull);
      expect(await ColorProfile.isGreyscale(png.outputPath), isTrue);
      expect((await ColorProfile.read(png.outputPath))?.bytes, grey.bytes);

      // FFmpeg's JPEG is three-component: a grey profile cannot describe it.
      final jpg = await run(
        still,
        lanczos2x.copyWith(imageFormat: ImageFormat.jpeg),
      );
      expect(jpg.error, isNull);
      expect(await ColorProfile.isGreyscale(jpg.outputPath), isFalse);
      expect(await ColorProfile.read(jpg.outputPath), isNull);
    });

    test('a plain Lanczos job never needs the temp folder', () async {
      // Before colour handling the Lanczos route wrote straight to the
      // output; an unusable temp folder must not break it now.
      final blocker = File(p.join(workspace.path, 'not_a_folder'))
        ..writeAsStringSync('x');
      final untagged = await makeStill('no_temp.png');
      final tagged = await makeTaggedStill(
        'no_temp_tagged.png',
        _fakeRgbProfile('Test Wide'),
      );
      // The last case would convert where it can: with no work folder for
      // the conversion it must fall back to the original, not fail.
      for (final (still, convert) in [
        (untagged, true),
        (tagged, false),
        (tagged, true),
      ]) {
        final reporter = JobReporter();
        final result = await Pipeline(
          outputDir: outputDir,
          tempDir: p.join(blocker.path, 'tmp'),
        ).process(
          file: still,
          rawOptions: lanczos2x.copyWith(convertToSrgb: convert),
          reporter: reporter,
        );
        await reporter.close();
        expect(result.error, isNull, reason: '${still.path} $convert');
      }
    });

    test('a profile that cannot be stamped does not fail the job', () async {
      final still = await makeTaggedStill(
        'stamp_fail.png',
        _fakeRgbProfile('Test Wide'),
      );
      // The result's name is predictable; a folder where its temp file must
      // go makes the stamping step fail after the upscale is done.
      final expected = p.join(outputDir, 'stamp_fail_lanczos-2x.png');
      Directory('$expected.icc.tmp').createSync(recursive: true);
      final log = <String>[];
      final result = await run(
        still,
        lanczos2x.copyWith(convertToSrgb: false),
        log: log,
      );
      expect(result.error, isNull);
      expect(result.outputPath, expected);
      expect(File(expected).existsSync(), isTrue);
      expect(log.join('\n'), contains('tidak bisa ditempel'));
    });

    test('an untagged still stays untagged and is not converted', () async {
      final still = await makeStill('untagged.png');
      final log = <String>[];
      final result = await run(still, lanczos2x, log: log);
      expect(result.error, isNull);
      expect(await ColorProfile.read(result.outputPath), isNull);
      expect(log.join('\n'), isNot(contains('sRGB')));
    });
  }, skip: _noFfmpeg);

  group('colour profile — Real-ESRGAN', () {
    test('a grey profile is dropped from the RGB the model writes', () async {
      final still = await makeGreyStill('grey_ai.png');
      await ColorProfile.embed(
        still.path,
        _fakeRgbProfile('Test Gray', space: 'GRAY'),
      );
      final result = await run(still, ai2x.copyWith(imageFormat: ImageFormat.png));
      expect(result.error, isNull);
      expect(await ColorProfile.read(result.outputPath), isNull);
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('the AI route keeps the profile Real-ESRGAN drops', () async {
      final profile = _fakeRgbProfile('Test Wide Gamut');
      final still = await makeTaggedStill('wide_ai.jpg', profile);
      final result = await run(still, ai2x.copyWith(convertToSrgb: false));
      expect(result.error, isNull);
      expect((await ColorProfile.read(result.outputPath))?.bytes,
          profile.bytes);
    }, timeout: const Timeout(Duration(minutes: 5)));
  }, skip: _noFfmpeg ?? (Binaries.isAvailable(Tool.realesrgan)
      ? false
      : 'realesrgan-ncnn-vulkan tidak terpasang di bin/'));

  group('colour profile — sRGB conversion (macOS)', () {
    late IccProfile p3;
    setUpAll(() => p3 = IccProfile(File(_displayP3).readAsBytesSync()));

    test('a Display P3 still comes out sRGB, with its colours moved',
        () async {
      final still = await makeTaggedStill('p3_convert.png', p3);
      final log = <String>[];
      final converted = await run(still, lanczos2x, log: log);
      final kept = await run(still, lanczos2x.copyWith(convertToSrgb: false));
      expect(converted.error, isNull);

      final out = await ColorProfile.read(converted.outputPath);
      expect(out?.isSrgb, isTrue, reason: out?.description);
      expect(log.join('\n'), contains('Display P3'));
      // testsrc2's saturated bars sit outside sRGB: a real conversion moves
      // them, a mere retag would leave every pixel where it was.
      expect(await meanDifference(converted.outputPath, kept.outputPath),
          greaterThan(1));
    });

    test('Cancel can reach a running conversion', () async {
      final still = await makeTaggedStill('p3_track.png', p3);
      final tracked = <Process>[];
      final out = p.join(workspace.path, 'p3_track_srgb.png');
      final result = await ColorProfile.convertToSrgb(
        still.path,
        out,
        track: (process) => (tracked..add(process)).last,
      );
      expect(result.ok, isTrue);
      expect(tracked, hasLength(1));
    });

    test('a failed conversion says what happened to the profile', () async {
      // Cut right after the profile: still readable as tagged, but neither
      // sips nor FFmpeg can open the image, so the conversion fails.
      Future<MediaFile> broken(String name, IccProfile profile) async {
        final still = await makeStill('$name.jpg');
        await ColorProfile.embed(still.path, profile);
        final bytes = File(still.path).readAsBytesSync();
        final sos = [
          for (var i = 0; i + 1 < bytes.length; i++)
            if (bytes[i] == 0xFF && bytes[i + 1] == 0xDA) i,
        ].first;
        File(still.path).writeAsBytesSync(bytes.sublist(0, sos));
        return still;
      }

      final rgbLog = <String>[];
      await run(await broken('broken_rgb', p3), lanczos2x, log: rgbLog);
      expect(rgbLog.join('\n'), contains('profil asli dipertahankan'));

      final cmykLog = <String>[];
      await run(
        await broken('broken_cmyk', _fakeRgbProfile('Test CMYK', space: 'CMYK')),
        lanczos2x,
        log: cmykLog,
      );
      final text = cmykLog.join('\n');
      expect(text, contains('profilnya dibuang'));
      expect(text, isNot(contains('dipertahankan')));
    });

    test('an sRGB still is left alone', () async {
      final srgb = ColorProfile.srgb()!;
      final still = await makeTaggedStill('srgb_already.png', srgb);
      final log = <String>[];
      final result = await run(still, lanczos2x, log: log);
      final off = await run(still, lanczos2x.copyWith(convertToSrgb: false));
      expect(result.error, isNull);
      expect((await ColorProfile.read(result.outputPath))?.isSrgb, isTrue);
      expect(log.join('\n'), isNot(contains('diubah')));
      expect(await meanDifference(result.outputPath, off.outputPath), 0);
    });

    test('the AI route converts too', () async {
      final still = await makeTaggedStill('p3_ai.jpg', p3);
      final result = await run(still, ai2x);
      expect(result.error, isNull);
      expect((await ColorProfile.read(result.outputPath))?.isSrgb, isTrue);
    }, skip: Binaries.isAvailable(Tool.realesrgan)
        ? false
        : 'realesrgan-ncnn-vulkan tidak terpasang di bin/',
        timeout: const Timeout(Duration(minutes: 5)));
  }, skip: _noFfmpeg ?? _noColorSync);

  group('video — RIFE frame path', () {
    test('RIFE interpolation reaches the target rate', () async {
      final clip = await makeClip('src_rife.mp4');
      final result = await run(
        clip,
        const ProcessOptions(
          fpsBoost: true,
          interpEngine: InterpEngine.rife,
          quality: Quality.fast,
        ),
      );

      expect(result.error, isNull);
      final info = await FfmpegRunner.probe(result.outputPath);
      expect(info.fps, closeTo(kTargetFps.toDouble(), 0.5));
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('lanczos survives the RIFE frame path', () async {
      // Regression: entering the frames path via RIFE skipped the direct-path
      // filter chain, so the Lanczos scale was dropped while the filename still
      // claimed `_lanczos-2x`.
      final clip = await makeClip('src_rife_lanczos.mp4');
      final result = await run(
        clip,
        const ProcessOptions(
          upscale: true,
          upscaleModel: UpscaleModel.lanczos,
          upscaleScale: 2,
          fpsBoost: true,
          interpEngine: InterpEngine.rife,
          quality: Quality.fast,
        ),
      );

      expect(result.error, isNull);
      final info = await FfmpegRunner.probe(result.outputPath);
      expect(info.width, _clipWidth * 2, reason: 'lanczos ikut hilang lagi');
      expect(info.height, _clipHeight * 2);
      expect(info.fps, closeTo(kTargetFps.toDouble(), 0.5));
    }, timeout: const Timeout(Duration(minutes: 10)));
  }, skip: _noFfmpeg ?? (Binaries.isAvailable(Tool.rife)
      ? false
      : 'rife-ncnn-vulkan tidak terpasang di bin/'));

  group('cancellation', () {
    test('cancel kills the running tool and leaves no partial output',
        () async {
      // minterpolate on a few seconds of 640x360 runs for many seconds, so the
      // cancel lands while ffmpeg is still writing.
      final path = p.join(workspace.path, 'src_cancel.mp4');
      final made = await Process.run(Binaries.require(Tool.ffmpeg), [
        '-y', '-hide_banner', '-loglevel', 'error',
        '-f', 'lavfi', '-i', 'testsrc2=size=640x360:rate=30:duration=8',
        '-pix_fmt', 'yuv420p', path,
      ]);
      expect(made.exitCode, 0, reason: made.stderr.toString());
      final clip = MediaFile.tryFrom(path)!;

      final pipeline = Pipeline(outputDir: outputDir, tempDir: tempDir);
      final reporter = JobReporter();
      final pending = pipeline.process(
        file: clip,
        rawOptions: const ProcessOptions(
          fpsBoost: true,
          interpEngine: InterpEngine.ffmpeg,
          quality: Quality.fast,
        ),
        reporter: reporter,
      );
      // Wait for ffmpeg to report frames, so the kill hits a live encode.
      await reporter.progress.firstWhere((f) => f != null && f > 0);
      final cancelledAt = DateTime.now();
      reporter.cancel();
      final result = await pending;
      final stopTook = DateTime.now().difference(cancelledAt);
      await reporter.close();

      expect(result.cancelled, isTrue);
      expect(result.isSuccess, isFalse);
      expect(result.error, isNull, reason: 'batal bukan kegagalan');
      expect(
        Directory(outputDir)
            .listSync()
            .any((e) => p.basename(e.path).startsWith('src_cancel')),
        isFalse,
        reason: 'file hasil setengah jadi tertinggal',
      );
      // Left alone this encode runs ~9s on an M1; a killed one returns at
      // once.
      expect(
        stopTook,
        lessThan(const Duration(seconds: 3)),
        reason: 'ffmpeg tetap jalan sampai selesai setelah dibatalkan',
      );
    }, timeout: const Timeout(Duration(minutes: 2)));
  }, skip: _noFfmpeg);

  group('disk space', () {
    test('a frames-path job the temp volume cannot hold is refused up front',
        () async {
      final clip = await makeClip('src_nodisk.mp4');
      final pipeline = Pipeline(
        outputDir: outputDir,
        tempDir: tempDir,
        freeSpace: (_) async => 10 * 1024 * 1024, // 10 MB free
      );
      final reporter = JobReporter();
      final result = await pipeline.process(
        file: clip,
        rawOptions: const ProcessOptions(
          fpsBoost: true,
          interpEngine: InterpEngine.rife,
          quality: Quality.fast,
        ),
        reporter: reporter,
      );
      await reporter.close();

      expect(result.error, contains('Ruang disk tidak cukup'));
      // Refused before extraction: no work folder was ever created.
      expect(
        Directory(tempDir)
            .listSync()
            .where((e) => p.basename(e.path).startsWith('labscale_')),
        isEmpty,
      );
    });
  }, skip: _noFfmpeg ?? (Binaries.isAvailable(Tool.rife)
      ? false
      : 'rife-ncnn-vulkan tidak terpasang di bin/'));
}
