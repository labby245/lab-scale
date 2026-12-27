/// FFmpeg/FFprobe orchestration: probing, filter chains, and encoding.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../l10n/strings.dart';
import '../models/process_options.dart';
import 'binaries.dart';
import 'job_log.dart';

/// Everything the encoder needs to know about the source file.
class MediaInfo {
  const MediaInfo({
    required this.width,
    required this.height,
    required this.fps,
    required this.frameCount,
    required this.durationSeconds,
    required this.hasAudio,
    required this.audioCodec,
    required this.colorPrimaries,
    required this.colorTransfer,
    required this.isHdr,
  });

  final int width;
  final int height;
  final double fps;
  final int frameCount;
  final double durationSeconds;
  final bool hasAudio;
  final String audioCodec;
  final String colorPrimaries;
  final String colorTransfer;
  final bool isHdr;

  static const MediaInfo unknown = MediaInfo(
    width: 1920,
    height: 1080,
    fps: 25,
    frameCount: 0,
    durationSeconds: 0,
    hasAudio: false,
    audioCodec: '',
    colorPrimaries: 'bt709',
    colorTransfer: 'bt709',
    isHdr: false,
  );
}

class EncoderSupport {
  const EncoderSupport(this._encoders);

  final Set<String> _encoders;

  bool has(String name) => _encoders.contains(name);

  bool get hasNvenc =>
      has('h264_nvenc') || has('hevc_nvenc') || has('av1_nvenc');

  /// Short human-readable summary shown under the codec selector, in [s] or
  /// the current language.
  String summary([S? s]) {
    final hw = <String>[
      if (has('h264_nvenc')) 'H.264 NVENC',
      if (has('hevc_nvenc')) 'HEVC NVENC',
      if (has('av1_nvenc')) 'AV1 NVENC',
      if (has('h264_videotoolbox')) 'H.264 VideoToolbox',
      if (has('hevc_videotoolbox')) 'HEVC VideoToolbox',
      if (has('h264_qsv') || has('hevc_qsv') || has('av1_qsv')) 'Intel Quick Sync',
      if (has('h264_amf') || has('hevc_amf') || has('av1_amf')) 'AMD AMF',
    ];
    return hw.isEmpty ? (s ?? S.current).cpuEncoderOnly : hw.join(' · ');
  }

  static const EncoderSupport none = EncoderSupport(<String>{});
}

class FfmpegRunner {
  FfmpegRunner._();

  // ── Quality presets ───────────────────────────────────────────────────────

  static const _x264 = {
    Quality.fast: ['-preset', 'veryfast', '-crf', '23'],
    Quality.balanced: ['-preset', 'medium', '-crf', '20'],
    Quality.better: ['-preset', 'slow', '-crf', '18'],
    Quality.best: ['-preset', 'veryslow', '-crf', '16'],
    Quality.ultra: ['-preset', 'placebo', '-crf', '0'],
  };

  static const _x265 = {
    Quality.fast: ['-preset', 'veryfast', '-crf', '26'],
    Quality.balanced: ['-preset', 'medium', '-crf', '23'],
    Quality.better: ['-preset', 'slow', '-crf', '21'],
    Quality.best: ['-preset', 'veryslow', '-crf', '19'],
    Quality.ultra: ['-preset', 'veryslow', '-crf', '12'],
  };

  static const _av1Cpu = {
    Quality.fast: ['-cpu-used', '8', '-crf', '32'],
    Quality.balanced: ['-cpu-used', '5', '-crf', '28'],
    Quality.better: ['-cpu-used', '4', '-crf', '24'],
    Quality.best: ['-cpu-used', '2', '-crf', '22'],
    Quality.ultra: ['-cpu-used', '1', '-crf', '18'],
  };

  static const _h264Nvenc = {
    Quality.fast: ['-preset', 'fast', '-rc:v', 'vbr', '-cq', '23', '-b:v', '0'],
    Quality.balanced: ['-preset', 'medium', '-rc:v', 'vbr', '-cq', '20', '-b:v', '0'],
    Quality.better: ['-preset', 'slow', '-rc:v', 'vbr', '-cq', '18', '-b:v', '0'],
    Quality.best: ['-preset', 'slow', '-rc:v', 'vbr', '-cq', '16', '-b:v', '0'],
    Quality.ultra: ['-preset', 'slow', '-rc:v', 'vbr', '-cq', '1', '-b:v', '0'],
  };

  static const _hevcNvenc = {
    Quality.fast: ['-preset', 'fast', '-rc:v', 'vbr', '-cq', '26', '-b:v', '0'],
    Quality.balanced: ['-preset', 'medium', '-rc:v', 'vbr', '-cq', '23', '-b:v', '0'],
    Quality.better: ['-preset', 'slow', '-rc:v', 'vbr', '-cq', '21', '-b:v', '0'],
    Quality.best: ['-preset', 'slow', '-rc:v', 'vbr', '-cq', '19', '-b:v', '0'],
    Quality.ultra: ['-preset', 'slow', '-rc:v', 'vbr', '-cq', '12', '-b:v', '0'],
  };

  static const _av1Nvenc = {
    Quality.fast: ['-preset', 'p3', '-rc:v', 'vbr', '-cq', '32', '-b:v', '0'],
    Quality.balanced: ['-preset', 'p4', '-rc:v', 'vbr', '-cq', '28', '-b:v', '0'],
    Quality.better: ['-preset', 'p5', '-rc:v', 'vbr', '-cq', '24', '-b:v', '0'],
    Quality.best: ['-preset', 'p6', '-rc:v', 'vbr', '-cq', '22', '-b:v', '0'],
    Quality.ultra: ['-preset', 'p7', '-rc:v', 'vbr', '-cq', '18', '-b:v', '0'],
  };

  static const _videoToolbox = {
    Quality.fast: ['-q:v', '45'],
    Quality.balanced: ['-q:v', '55'],
    Quality.better: ['-q:v', '65'],
    Quality.best: ['-q:v', '75'],
    Quality.ultra: ['-q:v', '90'],
  };

  /// Intel Quick Sync. `-global_quality` is ICQ, the constant-quality mode,
  /// on the scale the CRF tables above use. Not yet verified on real Intel
  /// hardware; a failure falls back to the CPU (see [_encodeWithFallback]).
  static const _qsv = {
    Quality.fast: ['-preset', 'veryfast', '-global_quality', '25'],
    Quality.balanced: ['-preset', 'medium', '-global_quality', '22'],
    Quality.better: ['-preset', 'slow', '-global_quality', '20'],
    Quality.best: ['-preset', 'slower', '-global_quality', '18'],
    Quality.ultra: ['-preset', 'veryslow', '-global_quality', '15'],
  };

  /// AMD AMF in constant-QP mode. Same caveat as [_qsv]: not yet verified on
  /// real AMD hardware, CPU fallback on failure.
  static const _amf = {
    Quality.fast: ['-quality', 'speed', '-rc', 'cqp', '-qp_i', '26', '-qp_p', '26'],
    Quality.balanced: ['-quality', 'balanced', '-rc', 'cqp', '-qp_i', '22', '-qp_p', '22'],
    Quality.better: ['-quality', 'quality', '-rc', 'cqp', '-qp_i', '20', '-qp_p', '20'],
    Quality.best: ['-quality', 'quality', '-rc', 'cqp', '-qp_i', '18', '-qp_p', '18'],
    Quality.ultra: ['-quality', 'quality', '-rc', 'cqp', '-qp_i', '14', '-qp_p', '14'],
  };

  /// FFmpeg's JPEG `-q:v`, lower is better. 1 also needs `-qmin 1`.
  static const jpegQuality = {
    Quality.fast: 8,
    Quality.balanced: 5,
    Quality.better: 3,
    Quality.best: 2,
    Quality.ultra: 1,
  };

  /// The longest side FFmpeg's JPEG encoder accepts.
  static const jpegMaxSide = 65500;

  /// Lays the picture over white, for formats without transparency. Done
  /// before any resize, so colours hidden under transparent pixels never
  /// bleed into the visible edges.
  static const _flattenOnWhite =
      'format=rgba,split[fg][bg];'
      '[bg]drawbox=c=white:t=fill:replace=1[white];'
      '[white][fg]overlay=format=rgb,format=rgb24';

  // ── Capability probing ────────────────────────────────────────────────────

  static EncoderSupport? _encoderCache;

  /// Hardware encoders whose presence in `-encoders` does not prove they work.
  ///
  /// FFmpeg lists these whenever the *build* has support compiled in, even when
  /// the machine has no such GPU or a driver too old for the SDK version. The
  /// only reliable check is to attempt a real encode.
  static const _hardwareEncoders = {
    'h264_nvenc', 'hevc_nvenc', 'av1_nvenc',
    'h264_videotoolbox', 'hevc_videotoolbox',
    'h264_qsv', 'hevc_qsv', 'av1_qsv',
    'h264_amf', 'hevc_amf', 'av1_amf',
  };

  static Future<EncoderSupport> encoders() async {
    final cached = _encoderCache;
    if (cached != null) return cached;

    final ffmpeg = Binaries.resolve(Tool.ffmpeg);
    if (ffmpeg == null) return EncoderSupport.none;

    try {
      final result = await Process.run(ffmpeg, ['-hide_banner', '-encoders']);
      final listed = <String>{};
      for (final line in const LineSplitter().convert(result.stdout as String)) {
        // Encoder rows look like: " V....D h264_nvenc  NVIDIA NVENC H.264"
        final match = RegExp(r'^\s*[VAS][\w.]{5}\s+(\S+)').firstMatch(line);
        if (match != null) listed.add(match.group(1)!);
      }

      // Software encoders are trustworthy; hardware ones get a trial run.
      final verified = listed.difference(_hardwareEncoders);
      for (final name in listed.intersection(_hardwareEncoders)) {
        if (await _canEncode(ffmpeg, name)) verified.add(name);
      }

      final support = EncoderSupport(verified);
      _encoderCache = support;
      return support;
    } on ProcessException {
      return EncoderSupport.none;
    }
  }

  /// Encodes one synthetic frame to /dev/null to prove the encoder opens.
  ///
  /// Uses `Process.start` rather than `Process.run` so a wedged driver can
  /// actually be killed — `Future.timeout` alone abandons the future while the
  /// child keeps running, leaking an ffmpeg process per probe.
  static Future<bool> _canEncode(String ffmpeg, String encoder) async {
    Process? process;
    try {
      process = await Process.start(ffmpeg, [
        '-hide_banner', '-loglevel', 'error', '-nostats',
        '-f', 'lavfi', '-i', 'nullsrc=s=256x256:d=1',
        '-c:v', encoder,
        '-frames:v', '1',
        '-f', 'null', '-',
      ]);
      // Drain both pipes; a full stdio buffer would deadlock the child.
      unawaited(process.stdout.drain<void>());
      unawaited(process.stderr.drain<void>());

      final exitCode = await process.exitCode.timeout(
        const Duration(seconds: 20),
        onTimeout: () {
          process!.kill(ProcessSignal.sigkill);
          return -1;
        },
      );
      return exitCode == 0;
    } on ProcessException {
      process?.kill(ProcessSignal.sigkill);
      return false;
    }
  }

  /// Forgets the probed encoder set. Used by tests and after a driver change.
  static void invalidateEncoderCache() {
    _encoderCache = null;
    _brokenEncoders.clear();
  }

  /// Hardware encoders that passed the one-frame trial but then failed on a
  /// real job this session. Skipped from then on, so a batch does not pay
  /// for a failed attempt on every file.
  static final Set<String> _brokenEncoders = {};

  @visibleForTesting
  static void debugSetEncoderSupport(EncoderSupport support) {
    _encoderCache = support;
    _brokenEncoders.clear();
  }

  static bool _isHardware(String encoder) => _hardwareEncoders.contains(encoder);

  /// Picks the best available encoder for [codec].
  /// Returns the encoder name plus its quality preset table.
  ///
  /// Hardware first — NVIDIA, then Apple, then Intel, then AMD — and the
  /// CPU encoder last. [cpuOnly] skips hardware entirely, for the retry after
  /// a hardware encoder fails mid-job.
  static Future<({String name, Map<Quality, List<String>> presets})>
      selectEncoder(VideoCodec codec, {bool cpuOnly = false}) async {
    final support = await encoders();
    bool usable(String name) =>
        support.has(name) &&
        !(_isHardware(name) && (cpuOnly || _brokenEncoders.contains(name)));

    final candidates = switch (codec) {
      VideoCodec.hevc => [
          ('hevc_nvenc', _hevcNvenc),
          ('hevc_videotoolbox', _videoToolbox),
          ('hevc_qsv', _qsv),
          ('hevc_amf', _amf),
          ('libx265', _x265),
        ],
      VideoCodec.av1 => [
          ('av1_nvenc', _av1Nvenc),
          ('av1_qsv', _qsv),
          ('av1_amf', _amf),
          ('libsvtav1', _av1Cpu),
          ('libaom-av1', _av1Cpu),
        ],
      VideoCodec.h264 => const <(String, Map<Quality, List<String>>)>[],
    };
    for (final (name, presets) in candidates) {
      if (usable(name)) return (name: name, presets: presets);
    }
    // H.264, and the last resort for a codec this build cannot encode.
    for (final (name, presets) in [
      ('h264_nvenc', _h264Nvenc),
      ('h264_videotoolbox', _videoToolbox),
      ('h264_qsv', _qsv),
      ('h264_amf', _amf),
    ]) {
      if (usable(name)) return (name: name, presets: presets);
    }
    return (name: 'libx264', presets: _x264);
  }

  // ── Probing ───────────────────────────────────────────────────────────────

  static Future<MediaInfo> probe(String path) async {
    final ffprobe = Binaries.resolve(Tool.ffprobe);
    if (ffprobe == null) return MediaInfo.unknown;

    try {
      final result = await Process.run(ffprobe, [
        '-v', 'error',
        '-show_streams',
        '-show_format',
        '-of', 'json',
        path,
      ]);
      if (result.exitCode != 0) return MediaInfo.unknown;

      final root = jsonDecode(result.stdout as String) as Map<String, dynamic>;
      final streams = (root['streams'] as List? ?? const [])
          .cast<Map<String, dynamic>>();
      final video = streams.firstWhere(
        (s) => s['codec_type'] == 'video',
        orElse: () => const {},
      );
      if (video.isEmpty) return MediaInfo.unknown;
      final audio = streams.firstWhere(
        (s) => s['codec_type'] == 'audio',
        orElse: () => const {},
      );

      final fps = _parseRational(video['r_frame_rate'] as String?) ?? 25.0;
      final duration = double.tryParse(
            (root['format']?['duration'] ?? '') as String,
          ) ??
          0.0;
      final declaredFrames = int.tryParse('${video['nb_frames'] ?? ''}') ?? 0;
      final frameCount =
          declaredFrames > 0 ? declaredFrames : (duration * fps).round();

      final primaries = (video['color_primaries'] as String?) ?? 'bt709';
      final transfer = (video['color_transfer'] as String?) ?? 'bt709';

      return MediaInfo(
        width: (video['width'] as num?)?.toInt() ?? 1920,
        height: (video['height'] as num?)?.toInt() ?? 1080,
        fps: fps,
        frameCount: frameCount,
        durationSeconds: duration,
        hasAudio: audio.isNotEmpty,
        audioCodec: (audio['codec_name'] as String?) ?? '',
        colorPrimaries: primaries,
        colorTransfer: transfer,
        isHdr: transfer == 'smpte2084' ||
            transfer == 'arib-std-b67' ||
            primaries == 'bt2020',
      );
    } on ProcessException {
      return MediaInfo.unknown;
    } on FormatException {
      return MediaInfo.unknown;
    }
  }

  static double? _parseRational(String? value) {
    if (value == null) return null;
    final parts = value.split('/');
    if (parts.length != 2) return double.tryParse(value);
    final num = double.tryParse(parts[0]);
    final den = double.tryParse(parts[1]);
    if (num == null || den == null || den == 0) return null;
    return num / den;
  }

  // ── Filter chains ─────────────────────────────────────────────────────────

  /// Builds the `-vf` chain. Returns null when no filtering is needed.
  static String? buildFilters({
    int? lanczosScale,
    bool minterpolate = false,
    double sharpness = 0.0,
  }) {
    final parts = <String>[
      if (lanczosScale != null && lanczosScale > 1)
        'scale=iw*$lanczosScale:ih*$lanczosScale:flags=lanczos',
      if (minterpolate)
        'minterpolate=fps=$kTargetFps:mi_mode=mci:mc_mode=aobmc:'
            'me_mode=bidir:vsbmc=1',
      if (sharpness > 0) _unsharp(sharpness),
    ];
    return parts.isEmpty ? null : parts.join(',');
  }

  static String _unsharp(double sharpness) {
    final amount = (sharpness * 1.5).toStringAsFixed(3);
    return 'unsharp=5:5:$amount:5:5:$amount';
  }

  /// Encoders able to carry 10-bit 4:2:0, which HDR needs.
  static const _tenBitCapable = {
    'libx264', 'libx265', 'libsvtav1', 'libaom-av1',
    'hevc_nvenc', 'av1_nvenc', 'hevc_videotoolbox',
    'hevc_qsv', 'av1_qsv',
  };

  /// Picks the pixel format, keeping 10 bits when the source is HDR and the
  /// chosen encoder can carry it.
  ///
  /// Quick Sync takes only its native NV12 / P010 layouts and rejects
  /// planar yuv420p outright.
  @visibleForTesting
  static String pixelFormatFor(MediaInfo info, String encoder) {
    final tenBit = info.isHdr && _tenBitCapable.contains(encoder);
    if (encoder.endsWith('_qsv')) return tenBit ? 'p010le' : 'nv12';
    return tenBit ? 'yuv420p10le' : 'yuv420p';
  }

  static const _tenBitFormats = {'yuv420p10le', 'p010le'};

  /// Colour tags must describe the pixels we actually wrote.
  ///
  /// Tagging PQ/bt2020 on an 8-bit yuv420p stream — which is what happens when
  /// an HDR source is squeezed through an encoder that cannot do 10-bit —
  /// produces a file players trust and then render with crushed, banded
  /// highlights. In that case the honest answer is bt709.
  static List<String> _colorArgs(MediaInfo info, String pixelFormat) {
    final keepsHdr = info.isHdr && _tenBitFormats.contains(pixelFormat);
    if (keepsHdr) {
      return [
        '-color_primaries', info.colorPrimaries,
        '-color_trc', info.colorTransfer,
        '-colorspace', 'bt2020nc',
      ];
    }
    return [
      '-color_primaries', 'bt709',
      '-color_trc', 'bt709',
      '-colorspace', 'bt709',
    ];
  }

  static List<String> _audioArgs(MediaInfo info) {
    if (!info.hasAudio) return ['-an'];
    // Copy AAC untouched; anything else gets a clean 192k AAC transcode.
    if (info.audioCodec == 'aac') return ['-c:a', 'copy'];
    return ['-c:a', 'aac', '-b:a', '192k'];
  }

  // ── Operations ────────────────────────────────────────────────────────────

  /// Single-pass transcode. Used when no per-frame AI stage is required.
  static Future<void> transcode({
    required String input,
    required String output,
    required ProcessOptions options,
    required MediaInfo info,
    required JobReporter reporter,
    ProgressSink? progress,
  }) async {
    final filters = buildFilters(
      lanczosScale: options.lanczosScale,
      minterpolate: options.fpsBoost && options.interpEngine == InterpEngine.ffmpeg,
      sharpness: options.effectiveSharpness,
    );
    final s = S.current;
    final expectedFrames = options.fpsBoost
        ? (info.durationSeconds * kTargetFps).round()
        : info.frameCount;

    await _encodeWithFallback(
      options: options,
      output: output,
      reporter: reporter,
      progress: progress,
      totalFrames: expectedFrames,
      announce: (encoder) => reporter.log(
        s.logDirectEncode(s.qualityLabel(options.quality), encoder),
      ),
      args: (encoder, presets) {
        final pixelFormat = pixelFormatFor(info, encoder);
        return [
          '-y', '-i', input,
          '-c:v', encoder,
          ...presets[options.quality]!,
          '-pix_fmt', pixelFormat,
          ..._colorArgs(info, pixelFormat),
          '-movflags', '+faststart',
          ..._audioArgs(info),
          if (filters != null) ...['-filter:v', filters],
          output,
        ];
      },
    );
    reporter.log(s.logEncodeDone);
  }

  /// Runs an encode, and if a hardware encoder fails partway — a driver that
  /// passed the one-frame trial but chokes on a real stream, or an encoder
  /// this app has not been able to test on that vendor's hardware — deletes
  /// the partial output and encodes again on the CPU. That encoder is then
  /// skipped for the rest of the session. A cancel is never retried.
  static Future<void> _encodeWithFallback({
    required ProcessOptions options,
    required String output,
    required JobReporter reporter,
    required ProgressSink? progress,
    required int totalFrames,
    required void Function(String encoder) announce,
    required List<String> Function(
      String encoder,
      Map<Quality, List<String>> presets,
    ) args,
  }) async {
    final first = await selectEncoder(options.codec);
    announce(first.name);
    try {
      await _run(
        args(first.name, first.presets),
        reporter: reporter,
        progress: progress,
        totalFrames: totalFrames,
      );
      return;
    } on PipelineException {
      if (!_isHardware(first.name)) rethrow;
      _brokenEncoders.add(first.name);
      final partial = File(output);
      if (partial.existsSync()) partial.deleteSync();
      final cpu = await selectEncoder(options.codec, cpuOnly: true);
      reporter.log(S.current.logHardwareFallback(first.name, cpu.name));
      await _run(
        args(cpu.name, cpu.presets),
        reporter: reporter,
        progress: progress,
        totalFrames: totalFrames,
      );
    }
  }

  /// Decodes every frame to lossless PNG in [framesDir].
  static Future<void> extractFrames({
    required String input,
    required String framesDir,
    required JobReporter reporter,
    required MediaInfo info,
    ProgressSink? progress,
  }) async {
    await Directory(framesDir).create(recursive: true);
    reporter.log(S.current.logExtract(info.frameCount));
    await _run(
      ['-y', '-i', input, p.join(framesDir, 'frame_%06d.png')],
      reporter: reporter,
      progress: progress,
      totalFrames: info.frameCount,
    );
    reporter.log(S.current.logExtractDone);
  }

  /// Re-assembles PNG frames into the final video, muxing the source audio.
  ///
  /// [postWidth]/[postHeight] resize the AI-upscaled frames down to the exact
  /// requested output size; [sharpness] applies the unsharp mask in the same
  /// pass, which is far cheaper than touching every PNG on disk.
  static Future<void> encodeFromFrames({
    required String framesDir,
    required double fps,
    required String audioSource,
    required String output,
    required ProcessOptions options,
    required MediaInfo info,
    required JobReporter reporter,
    int? postWidth,
    int? postHeight,
    double sharpness = 0.0,
    bool minterpolate = false,
    ProgressSink? progress,
  }) async {
    final s = S.current;
    final filterParts = <String>[
      if (postWidth != null && postHeight != null)
        'scale=$postWidth:$postHeight:flags=lanczos',
      if (minterpolate)
        'minterpolate=fps=$kTargetFps:mi_mode=mci:mc_mode=aobmc:'
            'me_mode=bidir:vsbmc=1',
      if (sharpness > 0) _unsharp(sharpness),
    ];

    final totalFrames = Directory(framesDir)
        .listSync()
        .where((e) => e.path.endsWith('.png'))
        .length;

    await _encodeWithFallback(
      options: options,
      output: output,
      reporter: reporter,
      progress: progress,
      totalFrames: totalFrames,
      announce: (encoder) =>
          reporter.log(s.logEncode(s.qualityLabel(options.quality), encoder)),
      args: (encoder, presets) {
        final pixelFormat = pixelFormatFor(info, encoder);
        return [
          '-y',
          '-framerate', fps.toString(),
          '-i', p.join(framesDir, 'frame_%06d.png'),
          if (info.hasAudio) ...['-i', audioSource],
          '-map', '0:v:0',
          if (info.hasAudio) ...['-map', '1:a:0?'],
          '-c:v', encoder,
          ...presets[options.quality]!,
          '-pix_fmt', pixelFormat,
          ..._colorArgs(info, pixelFormat),
          '-movflags', '+faststart',
          ..._audioArgs(info),
          if (filterParts.isNotEmpty) ...['-filter:v', filterParts.join(',')],
          output,
        ];
      },
    );
    reporter.log(s.logEncodeDone);
  }

  /// Decodes a still into an upright 8-bit RGB(A) PNG for Real-ESRGAN.
  ///
  /// The upscaler reads images itself, and reads them worse than FFmpeg: it
  /// ignores EXIF orientation, so a phone photo came back on its side, and
  /// it cannot open TIFF or BMP at all (yet exits 0). FFmpeg applies the
  /// orientation and reads every format LabScale accepts. Written without
  /// compression: it lives in the work folder for seconds, and a 12 MP
  /// photo takes 0.1 s this way against 1.7 s at the default level.
  static Future<void> normalizeStill({
    required String input,
    required String output,
    required JobReporter reporter,
    bool flatten = false,
  }) async {
    await _run(
      [
        '-y', '-i', input,
        '-frames:v', '1',
        '-filter:v',
        // Least lossy of the two: grey becomes RGB, alpha stays.
        flatten ? _flattenOnWhite : 'format=pix_fmts=rgb24|rgba',
        '-compression_level', '0',
        output,
      ],
      reporter: reporter,
    );
  }

  /// Whether any pixel of a still is less than fully opaque.
  ///
  /// Looks at the pixels, not the format: screenshots and exports often carry
  /// an alpha channel that is opaque throughout. When it cannot tell it says
  /// true, the answer that never costs the user their transparency.
  static Future<bool> hasTransparency(
    String input, {
    required JobReporter reporter,
  }) async {
    final ffmpeg = Binaries.resolve(Tool.ffmpeg);
    if (ffmpeg == null) return true;
    try {
      final process = reporter.track(
        await Process.start(ffmpeg, [
          '-hide_banner', '-loglevel', 'error', '-nostats',
          '-i', input,
          '-frames:v', '1',
          '-filter:v',
          'format=rgba,alphaextract,signalstats,'
              'metadata=print:key=lavfi.signalstats.YMIN:file=-',
          '-f', 'null', '-',
        ]),
      );
      unawaited(process.stderr.drain<void>());
      final out = await process.stdout.transform(utf8.decoder).join();
      await process.exitCode;
      final lowest = RegExp(r'YMIN=(\d+)').firstMatch(out)?.group(1);
      return lowest != '255';
    } on ProcessException {
      return true;
    }
  }

  /// Applies a resize and/or unsharp mask to a single still image.
  ///
  /// [flatten] puts transparent areas on white first.
  ///
  /// Pass either [lanczosScale] (a multiplier) or an explicit
  /// [targetWidth]/[targetHeight] pair, not both.
  static Future<void> filterImage({
    required String input,
    required String output,
    required JobReporter reporter,
    int? lanczosScale,
    int? targetWidth,
    int? targetHeight,
    double sharpness = 0.0,
    Quality quality = Quality.ultra,
    bool flatten = false,
  }) async {
    final explicitSize = targetWidth != null && targetHeight != null;
    final parts = <String>[
      if (flatten) _flattenOnWhite,
      if (explicitSize) 'scale=$targetWidth:$targetHeight:flags=lanczos',
      if (!explicitSize && lanczosScale != null && lanczosScale > 1)
        'scale=iw*$lanczosScale:ih*$lanczosScale:flags=lanczos',
      if (sharpness > 0) _unsharp(sharpness),
    ];
    final filters = parts.isEmpty ? null : parts.join(',');
    final isJpeg = output.toLowerCase().endsWith('.jpg') ||
        output.toLowerCase().endsWith('.jpeg');

    await _run(
      [
        '-y', '-i', input,
        if (filters != null) ...['-filter:v', filters],
        if (isJpeg) ...['-qmin', '1', '-q:v', '${jpegQuality[quality]}'],
        '-frames:v', '1',
        output,
      ],
      reporter: reporter,
    );
  }

  // ── Process plumbing ──────────────────────────────────────────────────────

  /// Runs FFmpeg, streaming `-progress` updates and keeping the stderr tail for
  /// error reporting.
  static Future<void> _run(
    List<String> args, {
    required JobReporter reporter,
    ProgressSink? progress,
    int totalFrames = 0,
  }) async {
    final ffmpeg = Binaries.require(Tool.ffmpeg);
    final fullArgs = [
      '-hide_banner',
      '-loglevel', 'error',
      '-nostats',
      if (progress != null) ...['-progress', 'pipe:1'],
      ...args,
    ];

    final process = reporter.track(await Process.start(ffmpeg, fullArgs));
    final stderrTail = <String>[];

    final stdoutDone = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
      if (progress == null || totalFrames <= 0) return;
      final match = RegExp(r'^frame=(\d+)').firstMatch(line);
      if (match != null) {
        final done = int.parse(match.group(1)!);
        progress(done / totalFrames);
      }
    }).asFuture<void>();

    final stderrDone = process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
      if (line.trim().isEmpty) return;
      stderrTail.add(line);
      if (stderrTail.length > 40) stderrTail.removeAt(0);
    }).asFuture<void>();

    final exitCode = await process.exitCode;
    await Future.wait([stdoutDone, stderrDone]);
    reporter.throwIfCancelled();

    if (exitCode != 0) {
      throw PipelineException(
        S.current.toolFailed('FFmpeg', exitCode),
        detail: stderrTail.join('\n'),
      );
    }
    progress?.call(1.0);
  }
}
