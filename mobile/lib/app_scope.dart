import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

import 'data/cover_cache.dart';
import 'models/album.dart';

import 'data/local/app_database.dart' hide Album;
import 'data/library_repository.dart';
import 'data/history_repository.dart';
import 'services/local_auth_service.dart';
import 'services/local_session_service.dart';
import 'services/session_token_store.dart';
import 'services/password_hasher.dart';
import 'data/release_repository.dart';
import 'services/camera_capture_service.dart';
import 'services/catalog_service.dart';
import 'services/catalogue_api.dart';
import 'services/frame_scan_api.dart';
import 'services/gallery_import_service.dart';
import 'services/live_scanner.dart';
import 'services/quest_live_scanner.dart';
import 'services/recognition_api.dart';
import 'services/recognition_service.dart';
import 'services/release_api.dart';
import 'services/release_details_service.dart';
import 'services/scan_photo_service.dart';
import 'services/streaming_service.dart';
import 'services/video_frames.dart';
import 'state/auth_controller.dart';
import 'state/history_store.dart';
import 'state/library_store.dart';
import 'state/preview_player.dart';
import 'state/recognition_session.dart';
import 'state/settings_controller.dart';
import 'state/shell_controller.dart';
import 'state/video_import_session.dart';

/// Base URL of the JamSCAN backend, from
/// `--dart-define=JAMSCAN_API_URL=http://10.0.2.2:8000` (the host machine as
/// seen from the Android emulator). Empty means offline mock services.
const apiUrl = String.fromEnvironment('JAMSCAN_API_URL');

/// [apiUrl] as a base URI that endpoint paths resolve against, or null when
/// no backend is configured.
Uri? configuredBackendUrl([String value = apiUrl]) {
  final text = value.trim();
  if (text.isEmpty) return null;
  // A trailing slash keeps a path prefix (`http://host/api/`) when
  // resolving `recognitions` or `releases/...` against it.
  return Uri.parse(text.endsWith('/') ? text : '$text/');
}

/// Services and app-wide state shared by every screen.
///
/// With a backend URL ([apiUrl], or [backendUrl] in tests) recognition,
/// manual search and release details all use the backend, and release
/// metadata is cached in the local database (S2-07). Without one the app
/// runs on the offline mocks, so every screen can still be demonstrated.
///
/// Pass replacements for any service to swap in a fake in tests.
class AppDependencies {
  AppDependencies({
    AuthController? auth,
    LibraryStore? library,
    HistoryStore? history,
    SessionTokenStore? sessionTokens,
    CameraCaptureService? camera,
    GalleryImportService? gallery,
    RecognitionService? recognition,
    CatalogService? catalog,
    SettingsController? settings,
    PreviewPlayer? player,
    StreamingService? streaming,
    LiveScanner? liveScanner,
    RecognitionSession? session,
    ReleaseDetailsService? releaseDetails,
    Uri? backendUrl,
    AppDatabase? database,
    VideoFrameSource? videoFrames,
    ScreenWake? screenWake,
    FrameScanApi? frameScan,
    CatalogueApi? catalogueAdditions,
    CoverCache? covers,
    VideoImportSession Function(AppDependencies deps)? videoImport,
    bool onQuest = false,
  }) : // A private field cannot be a named initialising formal.
       // ignore: prefer_initializing_formals
       _videoImport = videoImport,

       videoFrames = videoFrames ?? const PlatformVideoFrames(),
       screenWake = screenWake ?? const PlatformVideoFrames(),
       camera = camera ?? CameraCaptureService(),
       gallery = gallery ?? GalleryImportService(),
       settings = settings ?? SettingsController(),
       player = player ?? PreviewPlayer(),
       shell = ShellController() {
    final url = backendUrl ?? configuredBackendUrl();
    this.frameScan =
        frameScan ?? (url == null ? MockFrameScanApi() : HttpFrameScanApi(url));
    // On a Meta Quest the headset camera is only reachable through the
    // native Camera2 bridge, not the camera plugin.
    this.liveScanner =
        liveScanner ??
        (onQuest
            ? QuestLiveScanner(api: this.frameScan)
            : CameraLiveScanner(api: this.frameScan));
    this.catalogueAdditions =
        catalogueAdditions ??
        (url == null || additionsKey.isEmpty
            ? const NoCatalogueApi()
            : HttpCatalogueApi(url, key: additionsKey));
    final releaseApi = url == null ? null : HttpReleaseApi(url);

    if (auth == null || (releaseDetails == null && releaseApi != null)) {
      _ownsDatabase = database == null;
      this.database = database ?? AppDatabase();
    } else {
      this.database = database;
    }
    final db = this.database;
    this.auth =
        auth ??
        AuthController.persistent(
          LocalAuthService(
            users: db!.userDao,
            passwords: const Argon2PasswordHasher(),
          ),
          sessions: LocalSessionService(
            db.sessionDao,
            sessionTokens ?? SecureSessionTokenStore(),
          ),
        );
    this.streaming =
        streaming ??
        StreamingService(
          this.auth,
          createdAt: db == null
              ? null
              : (id) async => (await db.userDao.findById(id))?.createdAt,
        );
    this.releaseDetails =
        releaseDetails ??
        (releaseApi == null || db == null
            ? const BasicReleaseDetails()
            : RepositoryReleaseDetails(
                ReleaseRepository(db, releaseApi.release),
              ));
    this.catalog =
        catalog ??
        (releaseApi == null
            ? MockCatalogService()
            : HttpCatalogService(releaseApi));
    this.session =
        session ??
        RecognitionSession(
          api: url == null ? MockRecognitionApi() : HttpRecognitionApi(url),
          details: this.releaseDetails,
        );
    // Without a backend the scripted mock keeps every scan-flow screen
    // reachable; with one, photos go to POST /scans like live frames. A
    // photo has no outline to carry forward, so it can wait longer.
    this.recognition =
        recognition ??
        (url == null
            ? MockRecognitionService()
            : ScanPhotoService(
                api: HttpFrameScanApi(
                  url,
                  timeout: const Duration(seconds: 10),
                ),
                details: this.releaseDetails,
              ));
    this.library =
        library ??
        (auth != null && database == null
            ? LibraryStore.mock(this.auth)
            : LibraryStore.persistent(this.auth, LibraryRepository(db!)));
    this.history =
        history ??
        (auth != null && database == null
            ? HistoryStore.mock(this.auth)
            : HistoryStore.persistent(this.auth, HistoryRepository(db!)));
    this.covers =
        covers ??
        CoverCache(
          directory: () async => Directory(
            '${(await getApplicationSupportDirectory()).path}/'
            '${CoverCache.folderName}',
          ),
          // Saved albums of every profile on the device, from the database.
          protectedAlbumIds: db?.albumDao.savedAlbumIds ?? _shownAlbumIds,
          storePath: db?.albumDao.setCoverPath,
        );
    unawaited(this.covers.init());
    this.library.addListener(_cacheSavedCovers);
  }

  /// Albums in the signed-in profile's lists, as currently shown.
  Iterable<Album> get _shownAlbums sync* {
    for (final list in library.lists) {
      for (final entry in list.entries) {
        yield entry.album;
      }
    }
  }

  Future<Set<String>> _shownAlbumIds() async => {
    for (final album in _shownAlbums) album.id,
  };

  /// A saved album gets its cover stored as soon as it appears in a list,
  /// including lists loaded from the database after signing in.
  void _cacheSavedCovers() {
    for (final album in _shownAlbums) {
      unawaited(covers.ensure(album, touch: false));
    }
  }

  late final AuthController auth;
  final CameraCaptureService camera;

  /// Reads frames out of picked videos (video import).
  final VideoFrameSource videoFrames;
  final ScreenWake screenWake;

  /// Whole-frame recognition (`POST /scans`), shared by the live camera
  /// and video import.
  late final FrameScanApi frameScan;
  final GalleryImportService gallery;
  late final RecognitionService recognition;
  late final CatalogService catalog;

  /// Offers covers of albums found by manual search after a failed scan,
  /// so the server can add them to recognition (S3-06).
  late final CatalogueApi catalogueAdditions;

  /// Loads full release details (Discogs metadata and previews) for
  /// recognised releases and selected search hits.
  late final ReleaseDetailsService releaseDetails;

  /// Shared database for local accounts, sessions, and release metadata.
  late final AppDatabase? database;
  bool _ownsDatabase = false;
  final SettingsController settings;
  final PreviewPlayer player;
  late final StreamingService streaming;
  late final LiveScanner liveScanner;

  /// Recognition jobs of the current scanning session (S2-11).
  late final RecognitionSession session;
  final ShellController shell;
  late final LibraryStore library;
  late final HistoryStore history;

  /// Covers stored on the device for offline display (S3-07).
  late final CoverCache covers;

  final VideoImportSession Function(AppDependencies deps)? _videoImport;

  /// A fresh import for one picked video. The caller disposes it.
  VideoImportSession newVideoImport() =>
      _videoImport?.call(this) ??
      VideoImportSession(
        frames: videoFrames,
        api: frameScan,
        details: releaseDetails,
        wake: screenWake,
      );

  void dispose() {
    if (_ownsDatabase) {
      unawaited(
        Future.wait([library.settled, history.settled])
            .then((_) => database?.close()),
      );
    }
    library.removeListener(_cacheSavedCovers);
    covers.dispose();
    liveScanner.dispose();
    session.dispose();
    player.dispose();
    streaming.dispose();
    library.dispose();
    history.dispose();
    settings.dispose();
    shell.dispose();
    auth.dispose();
  }
}

/// Makes [AppDependencies] available to every route.
class AppScope extends InheritedWidget {
  const AppScope({super.key, required this.dependencies, required super.child});

  final AppDependencies dependencies;

  /// Reads the dependencies without subscribing to rebuilds. Screens listen
  /// to the individual controllers with `ListenableBuilder` instead.
  static AppDependencies of(BuildContext context) {
    final scope = context.getInheritedWidgetOfExactType<AppScope>();
    assert(scope != null, 'No AppScope above this context.');
    return scope!.dependencies;
  }

  @override
  bool updateShouldNotify(AppScope oldWidget) {
    return dependencies != oldWidget.dependencies;
  }
}
