import 'dart:convert';
import 'dart:io';

/// Metadata about a single recording file on disk.
class RecordingInfo {
  RecordingInfo({
    required this.file,
    required this.cameraName,
    required this.startedAt,
    required this.sizeBytes,
  });

  final String file;
  final String cameraName;
  final DateTime startedAt;
  final int sizeBytes;

  Map<String, dynamic> toJson() => {
        'file': file,
        'camera': cameraName,
        'startedAt': startedAt.toUtc().toIso8601String(),
        'sizeBytes': sizeBytes,
      };
}

/// Builds a safe filename for a fresh recording. The filesystem name is
/// `<sanitized>_<UTC timestamp>.ivf`. Unsafe characters are replaced
/// with `_`; the result is always non-empty and matches
/// `[A-Za-z0-9._-]{1,64}`.
String sanitizeCameraName(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return 'camera';
  final safe = trimmed.replaceAll(RegExp(r'[^A-Za-z0-9._\-]'), '_');
  final clipped = safe.length > 64 ? safe.substring(0, 64) : safe;
  return clipped.isEmpty ? 'camera' : clipped;
}

/// `<name>_YYYYMMDDTHHMMSSZ.ivf`. The timestamp is UTC so the names
/// sort lexicographically.
String recordingFilename(String cameraName, DateTime startedAt) {
  final utc = startedAt.toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  final stamp = '${utc.year.toString().padLeft(4, '0')}'
      '${two(utc.month)}${two(utc.day)}'
      'T${two(utc.hour)}${two(utc.minute)}${two(utc.second)}Z';
  return '${sanitizeCameraName(cameraName)}_$stamp.ivf';
}

/// Returns every `.ivf` file in [dir], parsed back into [RecordingInfo]
/// from the filename convention. Files that don't match the convention
/// are still listed but with `cameraName='?'` and `startedAt = mtime`.
List<RecordingInfo> listRecordings(Directory dir) {
  if (!dir.existsSync()) return const [];
  final out = <RecordingInfo>[];
  for (final ent in dir.listSync()) {
    if (ent is! File) continue;
    final name = ent.uri.pathSegments.last;
    if (!name.toLowerCase().endsWith('.ivf')) continue;
    final stat = ent.statSync();
    final parsed = _parseFilename(name);
    out.add(RecordingInfo(
      file: name,
      cameraName: parsed?.$1 ?? '?',
      startedAt: parsed?.$2 ?? stat.modified,
      sizeBytes: stat.size,
    ));
  }
  out.sort((a, b) => b.startedAt.compareTo(a.startedAt));
  return out;
}

(String, DateTime)? _parseFilename(String name) {
  final m = RegExp(
    r'^(.+?)_(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z\.ivf$',
    caseSensitive: false,
  ).firstMatch(name);
  if (m == null) return null;
  try {
    final dt = DateTime.utc(
      int.parse(m.group(2)!),
      int.parse(m.group(3)!),
      int.parse(m.group(4)!),
      int.parse(m.group(5)!),
      int.parse(m.group(6)!),
      int.parse(m.group(7)!),
    );
    return (m.group(1)!, dt);
  } catch (_) {
    return null;
  }
}

/// Reject paths that try to escape the recordings directory.
bool isSafeRecordingName(String name) {
  if (name.isEmpty) return false;
  if (name.contains('/') || name.contains('\\')) return false;
  if (name.contains('..')) return false;
  return RegExp(r'^[A-Za-z0-9._\-]+\.ivf$', caseSensitive: false)
      .hasMatch(name);
}

/// Convenience JSON encoder used by the HTTP layer.
String encodeRecordingList(List<RecordingInfo> items) =>
    const JsonEncoder().convert(
      {'recordings': items.map((e) => e.toJson()).toList()},
    );
