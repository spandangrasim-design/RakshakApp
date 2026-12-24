import 'dart:io';
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Photos only pass through the phone: the camera and picker plugins write a temporary file in the app's
/// private storage, we read it into memory and delete the file straight away.
/// Nothing here can touch the user's gallery: only files inside the app's own folders are deleted.

const _photoExtensions = ['.jpg', '.jpeg', '.png', '.webp', '.heic', '.heif'];

/// Reads the photo, then deletes the temporary file behind it. A failed delete never blocks the report;
/// [sweepOldPhotos] picks the file up on a later start.
Future<Uint8List> readAndDeletePhoto(XFile photo) async {
  try {
    return await photo.readAsBytes();
  } finally {
    await _deleteIfOurs(photo.path);
  }
}

/// Call once at app start. Removes temporary photos left behind by a crash, a cancelled report or an older
/// version of the app. Photos waiting to sync are not files in this folder, so they are never affected.
Future<void> sweepOldPhotos({Duration olderThan = const Duration(minutes: 10)}) async {
  try {
    final dir = await getTemporaryDirectory();
    if (!await dir.exists()) return;
    final cutoff = DateTime.now().subtract(olderThan);
    await for (final e in dir.list(recursive: true, followLinks: false).handleError((Object _) {})) {
      if (e is! File) continue;
      final name = e.path.toLowerCase();
      if (!_photoExtensions.any(name.endsWith)) continue;
      try {
        if ((await e.lastModified()).isBefore(cutoff)) await e.delete();
      } catch (_) {}
    }
  } catch (e) {
    debugPrint('Photo sweep failed: $e');
  }
}

Future<void> _deleteIfOurs(String path) async {
  try {
    final file = File(path);
    if (!await file.exists()) return;
    final real = await file.resolveSymbolicLinks();
    final ownFolders = [
      await getTemporaryDirectory(),
      await getApplicationDocumentsDirectory(), // the iOS camera plugin writes here
      Directory.systemTemp, // the iOS picker writes here
    ];
    for (final dir in ownFolders) {
      if (!await dir.exists()) continue;
      final root = await dir.resolveSymbolicLinks();
      if (real.startsWith('$root${Platform.pathSeparator}')) {
        await file.delete();
        return;
      }
    }
  } catch (e) {
    debugPrint('Temporary photo not deleted: $e');
  }
}
