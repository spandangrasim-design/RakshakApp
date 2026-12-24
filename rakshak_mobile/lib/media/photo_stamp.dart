import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;

class _StampJob {
  final Uint8List bytes;
  final List<String> lines;
  final int maxSide;
  final int quality;
  const _StampJob(this.bytes, this.lines, this.maxSide, this.quality);
}

/// Shrinks the photo (longest side [maxSide] px, JPEG [quality]) and prints [lines] on a dark strip at the
/// bottom. Runs in a background isolate so the screen does not freeze. If anything fails, the original
/// photo is returned unchanged so a scan is never blocked by the watermark.
Future<Uint8List> stampPhoto(Uint8List bytes, List<String> lines, {int maxSide = 1280, int quality = 70}) async {
  try {
    return await compute(_stamp, _StampJob(bytes, lines, maxSide, quality));
  } catch (e) {
    debugPrint('stampPhoto failed: $e');
    return bytes;
  }
}

/// Same shrink and compression as [stampPhoto], without the text strip.
Future<Uint8List> shrinkPhoto(Uint8List bytes, {int maxSide = 1280, int quality = 60}) =>
    stampPhoto(bytes, const [], maxSide: maxSide, quality: quality);

Uint8List _stamp(_StampJob job) {
  var im = img.decodeImage(job.bytes);
  if (im == null) return job.bytes;
  im = img.bakeOrientation(im);
  if (im.width >= im.height ? im.width > job.maxSide : im.height > job.maxSide) {
    im = im.width >= im.height
        ? img.copyResize(im, width: job.maxSide)
        : img.copyResize(im, height: job.maxSide);
  }
  if (job.lines.isEmpty) return Uint8List.fromList(img.encodeJpg(im, quality: job.quality));
  final big = im.width >= 900;
  final font = big ? img.arial24 : img.arial14;
  final lineH = big ? 30 : 18;
  final pad = big ? 12 : 8;
  final stripH = job.lines.length * lineH + pad * 2;
  final top = im.height - stripH;
  img.fillRect(im, x1: 0, y1: top, x2: im.width, y2: im.height, color: img.ColorRgba8(0, 0, 0, 165));
  for (var i = 0; i < job.lines.length; i++) {
    img.drawString(im, job.lines[i], font: font, x: pad, y: top + pad + i * lineH, color: img.ColorRgb8(255, 255, 255));
  }
  return Uint8List.fromList(img.encodeJpg(im, quality: job.quality));
}

/// "02-Dec-2026 17:38:05 UTC+05:30" (device clock, with its own time-zone offset)
String stampTime(DateTime t) {
  const m = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  String two(int n) => n.toString().padLeft(2, '0');
  final l = t.toLocal();
  final o = l.timeZoneOffset;
  final sign = o.isNegative ? '-' : '+';
  final oh = o.inMinutes.abs() ~/ 60;
  final om = o.inMinutes.abs() % 60;
  return '${two(l.day)}-${m[l.month - 1]}-${l.year} ${two(l.hour)}:${two(l.minute)}:${two(l.second)} UTC$sign${two(oh)}:${two(om)}';
}
