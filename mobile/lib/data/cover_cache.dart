import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../models/album.dart';
import '../widgets/album_art.dart' show coverImageUrl;

/// Saves a downloaded cover's path for a Discogs release (`albums.cover_path`),
/// or clears it with null when the file is removed.
typedef CoverPathStore = Future<void> Function(
  String releaseId,
  String? relativePath,
);

/// Cover images kept on the device so albums show their artwork offline
/// (S3-07).
///
/// - A cover is downloaded once, when Album Details opens or the album is
///   saved to a list, and stored as `covers/<album id>-<url hash>.img`. The
///   hash makes a changed cover URL a new file, so an outdated image is
///   never shown.
/// - [fileFor] answers synchronously from an in-memory index, so widgets
///   can show the local copy first without touching the disk on every build.
/// - When the files exceed [maxBytes], the least recently viewed covers are
///   removed, except those of saved albums ([protectedAlbumIds]).
///
/// Listeners are notified when the index is loaded and when a cover is
/// added or removed, so cover widgets switch to the local copy.
class CoverCache extends ChangeNotifier {
  CoverCache({
    required Future<Directory> Function() directory,
    http.Client? client,
    this.maxBytes = defaultMaxBytes,
    Future<Set<String>> Function()? protectedAlbumIds,
    this.storePath,
    this.timeout = const Duration(seconds: 15),
    this.retryAfter = const Duration(minutes: 5),
    DateTime Function()? clock,
  }) : // A private field cannot be a named initialising formal.
       // ignore: prefer_initializing_formals
       _directory = directory,
       _client = client ?? http.Client(),
       _ownsClient = client == null,
       _protected = protectedAlbumIds ?? (() async => const {}),
       _clock = clock ?? DateTime.now;

  /// A cache that never stores anything: covers always come from the
  /// network. Used by tests and when no storage folder is available.
  CoverCache.disabled()
    : this(directory: () async => throw const FileSystemException('disabled'));

  /// About 200 covers of 250 KB. Saved albums are kept even above it.
  static const int defaultMaxBytes = 50 * 1024 * 1024;

  /// Larger downloads are refused: Discogs covers are well below this.
  static const int maxFileBytes = 10 * 1024 * 1024;

  /// Folder name inside the app's support directory; `cover_path` values
  /// start with it.
  static const String folderName = 'covers';

  final Future<Directory> Function() _directory;
  final http.Client _client;
  final bool _ownsClient;
  final Future<Set<String>> Function() _protected;
  final DateTime Function() _clock;
  final int maxBytes;
  final CoverPathStore? storePath;
  final Duration timeout;

  /// A cover that failed to download is not tried again before this.
  final Duration retryAfter;

  Directory? _dir;
  Future<void>? _ready;
  bool _disposed = false;
  final Map<String, _Entry> _index = {};
  final Map<String, Future<File?>> _inFlight = {};
  final Map<String, DateTime> _failedAt = {};

  /// Whether the index has been read and covers can be stored.
  bool get isReady => _dir != null;

  /// Total size of the stored covers in bytes.
  int get totalBytes => _index.values.fold(0, (sum, e) => sum + e.bytes);

  /// Number of stored covers.
  int get length => _index.length;

  /// Reads the folder once. Safe to call many times; failures leave the
  /// cache disabled (covers then come from the network).
  Future<void> init() => _ready ??= _load();

  Future<void> _load() async {
    try {
      final dir = await _directory();
      await dir.create(recursive: true);
      await for (final item in dir.list()) {
        if (item is! File) continue;
        final name = _baseName(item.path);
        if (name.endsWith('.part')) {
          // Left over from an interrupted download.
          await _deleteQuietly(item);
          continue;
        }
        if (!name.endsWith('.img')) continue;
        final stat = await item.stat();
        _index[name] = _Entry(stat.size, stat.modified);
      }
      _dir = dir;
    } catch (error) {
      debugPrint('Cover cache disabled: $error');
      return;
    }
    await prune();
    _notify();
  }

  /// The stored cover of [album], or null when it is not on the device.
  File? fileFor(Album? album) {
    final dir = _dir;
    final name = _nameFor(album);
    if (dir == null || name == null || !_index.containsKey(name)) return null;
    return File('${dir.path}/$name');
  }

  /// Makes sure [album]'s cover is on the device and returns the file, or
  /// null when it has no HTTPS cover or the download failed.
  ///
  /// With [touch] the cover counts as just viewed, which keeps it longest
  /// when the cache is cleaned up.
  Future<File?> ensure(Album album, {bool touch = true}) async {
    await init();
    final url = coverImageUrl(album);
    final name = _nameFor(album);
    final dir = _dir;
    if (url == null || name == null || dir == null || _disposed) return null;

    final existing = _index[name];
    if (existing != null) {
      if (touch) await _touch(dir, name, existing);
      return File('${dir.path}/$name');
    }
    final failed = _failedAt[name];
    if (failed != null && _clock().difference(failed) < retryAfter) {
      return null;
    }
    // The callback must not return the removed future: whenComplete would
    // then wait for this download to finish, which never happens.
    return _inFlight[name] ??= _download(dir, name, album, url).whenComplete(
      () {
        _inFlight.remove(name);
      },
    );
  }

  /// Removes [album]'s stored cover, for example when it cannot be decoded.
  Future<void> evict(Album album) async {
    final dir = _dir;
    final name = _nameFor(album);
    if (dir == null || name == null || _index.remove(name) == null) return;
    await _deleteQuietly(File('${dir.path}/$name'));
    await _storePath(_albumKey(name), null);
    _notify();
  }

  /// Removes the least recently viewed covers until the cache fits in
  /// [maxBytes]. Covers of saved albums are never removed.
  Future<void> prune() async {
    final dir = _dir;
    if (dir == null || totalBytes <= maxBytes) return;
    Set<String> saved;
    try {
      saved = await _protected();
    } catch (error) {
      // Without the list of saved albums nothing is safe to remove.
      debugPrint('Cover cleanup skipped: $error');
      return;
    }
    final keep = {for (final id in saved) _safe(id)};
    final candidates =
        _index.entries.where((e) => !keep.contains(_albumKey(e.key))).toList()
          ..sort((a, b) => a.value.lastUsed.compareTo(b.value.lastUsed));
    var total = totalBytes;
    var removed = false;
    for (final candidate in candidates) {
      if (total <= maxBytes) break;
      _index.remove(candidate.key);
      total -= candidate.value.bytes;
      removed = true;
      await _deleteQuietly(File('${dir.path}/${candidate.key}'));
      await _storePath(_albumKey(candidate.key), null);
    }
    if (removed) _notify();
  }

  Future<File?> _download(
    Directory dir,
    String name,
    Album album,
    Uri url,
  ) async {
    final part = File('${dir.path}/$name.part');
    try {
      final response = await _client.get(url).timeout(timeout);
      final bytes = response.bodyBytes;
      if (response.statusCode != 200) {
        throw HttpException('HTTP ${response.statusCode}', uri: url);
      }
      if (bytes.isEmpty || bytes.length > maxFileBytes) {
        throw HttpException('unexpected size ${bytes.length}', uri: url);
      }
      if (!looksLikeImage(bytes)) {
        throw HttpException('not an image', uri: url);
      }
      // Written next to the final name and renamed, so a crash never
      // leaves a half-written cover that looks complete.
      await part.writeAsBytes(bytes, flush: true);
      final file = await part.rename('${dir.path}/$name');
      if (_disposed) return file;
      _failedAt.remove(name);
      _index[name] = _Entry(bytes.length, _clock());
      await _removeOlderVersions(dir, name);
      await _storePath(_albumKey(name), '$folderName/$name');
      await prune();
      _notify();
      return _index.containsKey(name) ? file : null;
    } catch (error) {
      _failedAt[name] = _clock();
      await _deleteQuietly(part);
      debugPrint('Cover download failed for ${album.id}: $error');
      return null;
    }
  }

  /// Deletes covers of the same album saved under an earlier URL.
  Future<void> _removeOlderVersions(Directory dir, String name) async {
    final key = _albumKey(name);
    final old = _index.keys
        .where((other) => other != name && _albumKey(other) == key)
        .toList();
    for (final other in old) {
      _index.remove(other);
      await _deleteQuietly(File('${dir.path}/$other'));
    }
  }

  Future<void> _touch(Directory dir, String name, _Entry entry) async {
    final now = _clock();
    entry.lastUsed = now;
    try {
      // The modification time keeps the order across restarts.
      await File('${dir.path}/$name').setLastModified(now);
    } on FileSystemException {
      // The order then only lasts until the app closes.
    }
  }

  Future<void> _storePath(String releaseId, String? path) async {
    final store = storePath;
    if (store == null) return;
    try {
      await store(releaseId, path);
    } catch (error) {
      debugPrint('Could not save cover path for $releaseId: $error');
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    if (_ownsClient) _client.close();
    super.dispose();
  }

  /// File name for [album]'s current cover URL, or null without one.
  static String? _nameFor(Album? album) {
    final url = album == null ? null : coverImageUrl(album);
    if (album == null || url == null) return null;
    return '${_safe(album.id)}-${_hash(url.toString())}.img';
  }

  /// The album part of a file name (everything before the last `-`).
  static String _albumKey(String name) =>
      name.substring(0, name.lastIndexOf('-'));

  /// Discogs release ids are digits; anything else is made file-safe.
  static String _safe(String id) =>
      id.replaceAll(RegExp(r'[^A-Za-z0-9_]'), '_');

  /// 64-bit FNV-1a, enough to tell cover URLs of one album apart.
  static String _hash(String text) {
    var hash = BigInt.parse('cbf29ce484222325', radix: 16);
    final prime = BigInt.parse('100000001b3', radix: 16);
    final mask = (BigInt.one << 64) - BigInt.one;
    for (final unit in text.codeUnits) {
      hash = ((hash ^ BigInt.from(unit)) * prime) & mask;
    }
    return hash.toRadixString(16).padLeft(16, '0');
  }

  static String _baseName(String path) =>
      path.substring(path.lastIndexOf(RegExp(r'[/\\]')) + 1);

  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // Already gone or locked; the next prune tries again.
    }
  }
}

/// Whether [bytes] start like a JPEG, PNG, GIF or WebP image.
@visibleForTesting
bool looksLikeImage(Uint8List bytes) {
  bool startsWith(List<int> magic, [int offset = 0]) {
    if (bytes.length < offset + magic.length) return false;
    for (var i = 0; i < magic.length; i++) {
      if (bytes[offset + i] != magic[i]) return false;
    }
    return true;
  }

  return startsWith([0xFF, 0xD8, 0xFF]) ||
      startsWith([0x89, 0x50, 0x4E, 0x47]) ||
      startsWith('GIF8'.codeUnits) ||
      (startsWith('RIFF'.codeUnits) && startsWith('WEBP'.codeUnits, 8));
}

class _Entry {
  _Entry(this.bytes, this.lastUsed);

  final int bytes;
  DateTime lastUsed;
}
