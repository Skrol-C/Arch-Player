import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../log.dart';

/// Per-job notification art: turns a QueueJob's `art` (remote URL
/// or on-disk path) into a local file the shade can show as the
/// notification's large icon. Remote files land in the temp dir
/// (transient by design: evictable cache is fine for shade art),
/// one file per job id, 15s guarded fetch. Everything degrades to
/// null (text-only notification), never throws.
abstract final class JobArt {
  static const _dirName = 'arch_job_art';

  /// One fetch per job id + art ref. Lanes run several tracks of the
  /// same album at once and they share the batch's art target, so
  /// without this two lanes would write the same file concurrently
  /// and the shade could read it half-written.
  static final Map<String, Future<String?>> _inflight = {};

  /// Resolve `art` to a local path, or null when there is nothing
  /// usable. Never throws.
  static Future<String?> resolve(String art, String jobId) {
    final key = '$jobId\u0000$art';
    final run = _inflight[key];
    if (run != null) return run;
    final fut = _resolve(art, jobId);
    _inflight[key] = fut;
    fut.whenComplete(() => _inflight.remove(key));
    return fut;
  }

  static Future<String?> _resolve(String art, String jobId) async {
    try {
      final ref = art.trim();
      if (ref.isEmpty) return null;
      if (ref.startsWith('https://') || ref.startsWith('http://')) {
        return await _fetch(ref, jobId);
      }
      final file = File(ref);
      if (await file.exists()) return ref;
      return null;
    } catch (e) {
      ArchLog.w('jobart', 'resolve failed: $e');
      return null;
    }
  }

  static Future<String?> _fetch(String url, String jobId) async {
    try {
      final res = await http
          .get(Uri.parse(url))
          .timeout(const Duration(seconds: 15));
      if (res.statusCode != 200 || res.bodyBytes.length < 512) return null;
      final dir = Directory(
          '${(await getTemporaryDirectory()).path}/$_dirName');
      if (!await dir.exists()) await dir.create(recursive: true);
      final ext = _extOf(res.headers['content-type'], url);
      final file = File('${dir.path}/$jobId$ext');
      await file.writeAsBytes(res.bodyBytes, flush: true);
      return file.path;
    } catch (e) {
      ArchLog.w('jobart', 'fetch failed: $e');
      return null;
    }
  }

  static String _extOf(String? mime, String url) {
    if (mime != null) {
      if (mime.contains('png')) return '.png';
      if (mime.contains('webp')) return '.webp';
    }
    final lower = url.toLowerCase();
    if (lower.contains('.png')) return '.png';
    if (lower.contains('.webp')) return '.webp';
    return '.jpg';
  }

  /// Drop all cached shade art (queue drained). Never throws.
  static Future<void> prune() async {
    try {
      final dir =
          Directory('${(await getTemporaryDirectory()).path}/$_dirName');
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (e) {
      ArchLog.w('jobart', 'prune failed: $e');
    }
  }
}
