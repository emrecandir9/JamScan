import '../history/history_feedback.dart';

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_scope.dart';
import '../../models/album.dart';
import '../../models/library.dart';
import '../../routing/app_navigation.dart';
import '../../services/camera_capture_service.dart';
import '../../services/gallery_import_service.dart';
import '../../services/live_scanner.dart';
import '../../services/recognition_error.dart';
import '../../services/recognition_service.dart';
import '../../state/history_store.dart';
import '../../state/recognition_session.dart';
import '../../vision/frame_scanner.dart';
import '../../state/shell_controller.dart';
import '../../theme/app_theme.dart';
import '../../widgets/album_art.dart';
import '../../widgets/common.dart';
import '../../widgets/live_camera_view.dart';
import '../../widgets/live_recognition_error_banner.dart';
import '../../widgets/live_results_panel.dart';
import '../../widgets/scan_mode_toggle.dart';
import '../../widgets/sign_in_prompt.dart';
import '../../widgets/taskbars.dart';
import '../../widgets/viewfinder.dart';
import '../album/save_album_sheet.dart';
import '../history/history_sheet.dart';
import '../video_import/start_video_import.dart';
import 'result_card.dart';
import 'scan_flow_screen.dart';

/// The Scan tab and start page of the app.
///
/// Wireframes 01 (camera), 02b (camera access off) and 10a-c (result
/// overlaid on the camera). The live preview and cover outlines come from
/// [LiveScanner] (S2-09), and the shutter photographs with the same camera.
/// When no live camera is available, the shutter falls back to the system
/// camera through [CameraCaptureService] (S1-03).
///
/// S3-01: the page opens in photo mode. Live analysis is off and each photo
/// is identified in the background, listed in the results strip, so the
/// user can keep photographing covers; a found album opens over the camera
/// when nothing else is shown. The Photo / Live toggle above the shutter
/// turns live scanning on.
class ScanScreen extends StatefulWidget {
  const ScanScreen({super.key});

  @override
  State<ScanScreen> createState() => _ScanScreenState();
}

class _ScanResult {
  const _ScanResult(this.album, this.photoPath);

  final Album album;
  final String? photoPath;
}

/// A photo being identified in the background (S3-01).
class _PhotoSearch {
  _PhotoSearch(
    this.id,
    this.path,
    this.historyScope, {
    this.skipQualityCheck = false,
  });

  final int id;
  final String path;

  /// The account that took the photo. The scan is recorded only for it, even
  /// when someone else has signed in by the time the search finishes (S3-05).
  final HistoryScope historyScope;

  /// Preserve the user's quality-check choice on a technical retry (S3-08).
  final bool skipQualityCheck;

  /// Null while the search runs.
  RecognitionOutcome? outcome;
}

class _ScanScreenState extends State<ScanScreen> with WidgetsBindingObserver {
  late final AppDependencies _deps = AppScope.of(context);
  late final LiveScanner _live = _deps.liveScanner;
  StreamSubscription<LiveMatch>? _matches;

  /// Set when the camera permission was refused.
  CameraCaptureStatus? _permissionProblem;
  bool _busy = false;
  _ScanResult? _result;
  ScanMode _mode = ScanMode.photo;

  /// False while another page is on top of the shell.
  bool _onTop = true;

  /// Photos identified in the background, newest first.
  final List<_PhotoSearch> _photos = [];
  int _nextPhotoId = 1;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _deps.shell.addListener(_onShellChanged);
    _live.addListener(_onLiveChanged);
    // Albums the server found in the live camera are listed at once
    // (FR-04); the session drops ones it has already listed.
    // Frames sent just before switching to photo mode are ignored.
    _matches = _live.matches.listen((match) {
      if (_mode != ScanMode.live) return;
      final job = _deps.session.addLiveMatch(match.jpeg, match.release);
      if (job != null) _deps.history.scopeFor(job);
    });
    if (_deps.shell.tab == AppTab.scan) {
      _live.start();
    }
    // Android may stop the app while the system camera is open.
    if (Platform.isAndroid) {
      _recoverCapture();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _deps.shell.removeListener(_onShellChanged);
    _matches?.cancel();
    _live
      ..removeListener(_onLiveChanged)
      ..stop();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Pause detection while another page (album details, the scan flow) is
    // on top; the camera keeps running so the preview resumes instantly.
    _onTop = ModalRoute.of(context)?.isCurrent ?? true;
    scheduleMicrotask(_syncAnalysis);
  }

  /// Frames are analysed only in live mode, while the scan page is on top.
  void _syncAnalysis() {
    _live.analysisPaused = !_onTop || _mode == ScanMode.photo;
  }

  void _setMode(ScanMode mode) {
    if (mode == _mode) return;
    setState(() => _mode = mode);
    _syncAnalysis();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        if (_deps.shell.tab == AppTab.scan) _live.start();
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        _live.stop();
    }
  }

  void _onLiveChanged() {
    if (!mounted) return;
    setState(() {
      _permissionProblem = switch (_live.state) {
        LiveScannerState.permissionDenied =>
          CameraCaptureStatus.permissionDenied,
        LiveScannerState.permissionPermanentlyDenied =>
          CameraCaptureStatus.permissionPermanentlyDenied,
        LiveScannerState.running => null,
        _ => _permissionProblem,
      };
    });
  }

  void _onShellChanged() {
    final shell = _deps.shell;
    if (shell.tab != AppTab.scan) {
      _deps.player.pause();
      _live.stop();
      return;
    }
    _live.start();
    final album = shell.takePendingResult();
    if (album != null) {
      _showResult(album, null);
    }
  }

  Future<void> _recoverCapture() async {
    final result = await _deps.camera.recoverLostCapture();
    if (!mounted || result == null) return;
    await _handleCapture(result);
  }

  Future<void> _capture() async {
    if (_busy) return;
    setState(() => _busy = true);
    _deps.player.pause();

    if (_live.state == LiveScannerState.running) {
      final path = await _live.takePicture();
      if (!mounted) return;
      setState(() => _busy = false);
      if (path == null) {
        _showMessage('Could not capture the photo. Please try again.');
      } else {
        await _identify(path);
      }
      return;
    }

    final result = await _deps.camera.capture();
    if (!mounted) return;
    setState(() => _busy = false);
    await _handleCapture(result);
  }

  Future<void> _handleCapture(CameraCaptureResult result) async {
    switch (result.status) {
      case CameraCaptureStatus.captured:
        setState(() => _permissionProblem = null);
        await _identify(result.photo!.path);
      case CameraCaptureStatus.cancelled:
        _showMessage('Capture cancelled.');
      case CameraCaptureStatus.permissionDenied:
      case CameraCaptureStatus.permissionPermanentlyDenied:
        setState(() => _permissionProblem = result.status);
      case CameraCaptureStatus.failed:
        _showMessage('Could not capture the photo. Please try again.');
    }
  }

  /// Gallery button: a single cover photo, or a shelf video to add every
  /// record in it (video import).
  Future<void> _chooseGalleryImport() async {
    if (_busy) return;
    final video = await showModalBottomSheet<bool>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              key: const Key('gallery.photo'),
              leading: const Icon(Icons.photo_outlined),
              title: const Text('Photo'),
              subtitle: const Text('Identify one album cover'),
              onTap: () => Navigator.of(context).pop(false),
            ),
            ListTile(
              key: const Key('gallery.video'),
              leading: const Icon(Icons.video_library_outlined),
              title: const Text('Video'),
              subtitle: const Text('Add every record on a shelf'),
              onTap: () => Navigator.of(context).pop(true),
            ),
          ],
        ),
      ),
    );
    if (!mounted || video == null) return;
    if (video) {
      _deps.player.pause();
      await startVideoImport(context);
    } else {
      await _importFromGallery();
    }
  }

  Future<void> _importFromGallery() async {
    if (_busy) return;
    setState(() => _busy = true);
    _deps.player.pause();

    final result = await _deps.gallery.importImage();
    if (!mounted) return;
    setState(() => _busy = false);

    switch (result.status) {
      case GalleryImportStatus.selected:
        await _identify(result.image!.path);
      case GalleryImportStatus.cancelled:
        break;
      case GalleryImportStatus.failed:
        _showMessage('Could not import the image. Please try again.');
    }
  }

  /// Identifies a photo: in the background while the live camera runs, so
  /// the camera stays usable (S3-01); otherwise on the scan flow page.
  Future<void> _identify(String? photoPath) async {
    if (photoPath != null && _live.state == LiveScannerState.running) {
      unawaited(_searchInBackground(photoPath));
      return;
    }
    final outcome = await AppNav.identify(context, imagePath: photoPath);
    if (!mounted || outcome == null) return;

    switch (outcome.action) {
      case ScanFlowAction.matched:
        _showResult(outcome.album!, photoPath);
      case ScanFlowAction.retake:
        // Back to the camera; the user takes the next photo (S3-01).
        break;
      case ScanFlowAction.searchManually:
        await _search(afterFailedScan: true, photoPath: photoPath);
    }
  }

  Future<void> _searchInBackground(
    String path, {
    bool skipQualityCheck = false,
    HistoryScope? historyScope,
  }) async {
    if (!mounted) return;
    final search = _PhotoSearch(
      _nextPhotoId++,
      path,
      historyScope ?? _deps.history.capture(),
      skipQualityCheck: skipQualityCheck,
    );
    setState(() => _photos.insert(0, search));
    await _runPhotoSearch(search);
  }

  /// A technical failure is not a recognition verdict (S3-08).
  Future<void> _runPhotoSearch(_PhotoSearch search) async {
    RecognitionOutcome outcome;
    try {
      outcome = await _deps.recognition.identify(
        imagePath: search.path,
        skipQualityCheck: search.skipQualityCheck,
      );
    } on RecognitionException catch (error) {
      outcome = RecognitionOutcome.failure(error);
    } on Exception {
      outcome = const RecognitionOutcome.failure(
        RecognitionException(
          kind: RecognitionErrorKind.unknown,
          message: 'Unexpected background recognition failure.',
        ),
      );
    }
    // The user may have dismissed the search meanwhile.
    if (!mounted || !_photos.contains(search)) return;
    setState(() => search.outcome = outcome);
    if (outcome.kind != RecognitionOutcomeKind.match) return;

    final album = outcome.candidates.first.album;
    _recordPhotoScan(search, album);
    // Open it at once unless the user is busy with something else; the
    // chip stays in the strip otherwise.
    final onTop = ModalRoute.of(context)?.isCurrent ?? true;
    final free = _result == null && onTop && _deps.shell.tab == AppTab.scan;
    if (free) {
      _dismissPhoto(search);
      _showResult(album, search.path);
    }
  }

  /// Retry the same photo and history scope without creating a duplicate job.
  Future<void> _retryPhoto(_PhotoSearch search) async {
    if (!mounted || !_photos.contains(search)) return;
    final outcome = search.outcome;
    if (outcome?.kind != RecognitionOutcomeKind.failure) return;
    final error = outcome?.error;
    if (error != null && !error.retryable) {
      _showMessage(error.userMessage);
      return;
    }
    // Clear the failure synchronously: repeated taps cannot start another
    // request while this photo is already being identified.
    setState(() => search.outcome = null);
    await _runPhotoSearch(search);
  }

  /// Saved in the background, so the result is not held up.
  void _recordPhotoScan(_PhotoSearch search, Album album) {
    unawaited(
      historyAction(
        context,
        () => _deps.history.recordScan(
          album,
          scope: search.historyScope,
          event: search,
        ),
      ),
    );
  }

  void _dismissPhoto(_PhotoSearch search) {
    setState(() => _photos.remove(search));
  }

  /// A tap on a background search's chip.
  Future<void> _openPhoto(_PhotoSearch search) async {
    final outcome = search.outcome;
    if (outcome == null) return;
    switch (outcome.kind) {
      case RecognitionOutcomeKind.match:
        _dismissPhoto(search);
        _showResult(outcome.candidates.first.album, search.path);
      case RecognitionOutcomeKind.candidates:
        await _pickCandidate(search, outcome.candidates);
      case RecognitionOutcomeKind.notRecognised:
        _dismissPhoto(search);
        await _search(afterFailedScan: true, photoPath: search.path);
      case RecognitionOutcomeKind.tooBlurry:
        await _resolveBlurry(search);
      case RecognitionOutcomeKind.failure:
        await _retryPhoto(search);
    }
  }

  Future<void> _pickCandidate(
    _PhotoSearch search,
    List<RecognitionCandidate> candidates,
  ) async {
    final choice = await showModalBottomSheet<int>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(24, 20, 24, 8),
                child: Text(
                  'Which one is it?',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
                ),
              ),
              for (final (i, candidate) in candidates.indexed)
                ListTile(
                  key: Key('photoReview.candidate.$i'),
                  leading: AlbumArt(album: candidate.album, size: 44),
                  title: Text(candidate.album.title),
                  subtitle: Text(candidate.album.artistYear),
                  trailing: Text(
                    '${(candidate.confidence * 100).round()}% match',
                  ),
                  onTap: () => Navigator.of(context).pop(i),
                ),
              TextButton(
                onPressed: () => Navigator.of(context).pop(-1),
                child: const Text('None of these – search manually'),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || choice == null) return;
    _dismissPhoto(search);
    if (choice < 0) {
      await _search(afterFailedScan: true, photoPath: search.path);
      return;
    }
    var album = candidates[choice].album;
    if (album.isPartial) {
      album = await _deps.releaseDetails.complete(album);
      if (!mounted) return;
    }
    _recordPhotoScan(search, album);
    _showResult(album, search.path);
  }

  Future<void> _resolveBlurry(_PhotoSearch search) async {
    final useAnyway = await showModalBottomSheet<bool>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              title: Text(
                'The photo is unclear',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
              ),
              subtitle: Text('It may be blurry or too dark.'),
            ),
            ListTile(
              key: const Key('photoReview.useAnyway'),
              leading: const Icon(Icons.check),
              title: const Text('Use photo anyway'),
              onTap: () => Navigator.of(context).pop(true),
            ),
            ListTile(
              leading: const Icon(Icons.search),
              title: const Text('Search manually'),
              onTap: () => Navigator.of(context).pop(false),
            ),
          ],
        ),
      ),
    );
    if (!mounted || useAnyway == null) return;
    _dismissPhoto(search);
    if (useAnyway) {
      await _searchInBackground(
        search.path,
        skipQualityCheck: true,
        historyScope: search.historyScope,
      );
    } else {
      await _search(afterFailedScan: true, photoPath: search.path);
    }
  }

  List<Widget> _photoChips() {
    return [
      for (final search in _photos)
        switch (search.outcome?.kind) {
          null => ScanStatusChip(
            key: ValueKey('photo-${search.id}'),
            label: 'Identifying photo',
          ),
          RecognitionOutcomeKind.match => ScanResultChip(
            key: ValueKey('photo-${search.id}'),
            album: search.outcome!.candidates.first.album,
            thumbnail: AlbumArt(
              album: search.outcome!.candidates.first.album,
              size: 40,
              radius: 0,
            ),
            onTap: () => _openPhoto(search),
            onDismiss: () => _dismissPhoto(search),
          ),
          RecognitionOutcomeKind.candidates => ScanStatusChip(
            key: ValueKey('photo-${search.id}'),
            label: 'Needs review',
            icon: Icons.help_outline,
            onTap: () => _openPhoto(search),
            onDismiss: () => _dismissPhoto(search),
          ),
          RecognitionOutcomeKind.notRecognised => ScanStatusChip(
            key: ValueKey('photo-${search.id}'),
            label: 'Not identified',
            icon: Icons.error_outline,
            onTap: () => _openPhoto(search),
            onDismiss: () => _dismissPhoto(search),
          ),
          RecognitionOutcomeKind.tooBlurry => ScanStatusChip(
            key: ValueKey('photo-${search.id}'),
            label: 'Unclear photo',
            icon: Icons.blur_on,
            onTap: () => _openPhoto(search),
            onDismiss: () => _dismissPhoto(search),
          ),
          RecognitionOutcomeKind.failure => ScanStatusChip(
            key: ValueKey('photo-${search.id}'),
            label: search.outcome!.error?.userTitle ?? 'Recognition failed',
            icon: search.outcome!.error?.retryable == false
                ? Icons.error_outline
                : Icons.refresh,
            onTap: () => _openPhoto(search),
            onDismiss: () => _dismissPhoto(search),
          ),
        },
    ];
  }

  /// [photoPath] is the photo that was not recognised: the album picked
  /// for it is offered to the catalogue (S3-06).
  Future<void> _search({
    bool afterFailedScan = false,
    String? photoPath,
  }) async {
    _deps.player.pause();
    final album = await AppNav.search(
      context,
      afterFailedScan: afterFailedScan,
      referenceImagePath: photoPath,
    );
    if (!mounted || album == null) return;
    _showResult(album, null);
  }

  Future<void> _openHistory() async {
    if (!_deps.auth.isSignedIn) {
      final signedIn = await showSignInPrompt(
        context,
        title: 'Sign in to keep your history',
        message:
            'Your scans and searches are saved to your account. '
            'Scanning and previews stay available without one.',
      );
      // Carry on to the history the user asked for once signed in.
      if (!signedIn || !mounted) return;
    }
    final album = await showHistorySheet(context);
    if (!mounted || album == null) return;
    _showResult(album, null);
  }

  void _showResult(Album album, String? photoPath) {
    setState(() => _result = _ScanResult(album, photoPath));
    _startPreview(album);
  }

  void _startPreview(Album album) {
    final player = _deps.player..stop();
    final top = album.topTracks;
    if (_deps.settings.autoplayTopTrack && top.isNotEmpty) {
      player.play(album, top.first);
    }
  }

  void _clearResult() {
    if (_result == null) return;
    _deps.player.stop();
    setState(() => _result = null);
  }

  Future<void> _openLiveResult(Album album) async {
    final job = _deps.session.liveJobs
        .where((job) => job.album?.id == album.id)
        .firstOrNull;
    await historyAction(
      context,
      () => _deps.history.recordScan(album, event: job),
    );
    if (!mounted) return;
    _startPreview(album);
    await AppNav.openAlbum(context, album);
  }

  /// Lets the user pick the right album when recognition was unsure
  /// (FR-12), or fall back to manual search.
  Future<void> _reviewLiveResult(RecognitionJob job) async {
    final choice = await showModalBottomSheet<int>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(24, 20, 24, 8),
                child: Text(
                  'Which one is it?',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
                ),
              ),
              for (final (i, candidate) in job.candidates.indexed)
                ListTile(
                  key: Key('review.candidate.$i'),
                  title: Text(candidate.title),
                  subtitle: Text(
                    [
                      candidate.artist,
                      if (candidate.year != null) '${candidate.year}',
                    ].join(' · '),
                  ),
                  trailing: Text('${(candidate.score * 100).round()}% match'),
                  onTap: () => Navigator.of(context).pop(i),
                ),
              TextButton(
                onPressed: () => Navigator.of(context).pop(-1),
                child: const Text('None of these – search manually'),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || choice == null) return;
    if (choice < 0) {
      _deps.session.dismiss(job);
      await _search(afterFailedScan: true);
      return;
    }
    final album = await _deps.session.resolve(job, job.candidates[choice]);
    if (!mounted) return;
    await _openLiveResult(album);
  }

  Future<void> _allowCamera() async {
    await _live.requestAccess();
    if (!mounted) return;
    if (_live.state == LiveScannerState.unavailable) {
      await _capture();
    }
  }

  Future<void> _openSettings() async {
    var opened = false;
    try {
      opened = await _deps.camera.openSettings();
    } on PlatformException {
      opened = false;
    }
    if (!mounted) return;
    _showMessage(
      opened
          ? 'After returning from settings, tap the shutter to take a photo.'
          : 'Could not open settings. Please open them from Android settings.',
    );
  }

  void _showMessage(String message) {
    showAppSnackBar(ScaffoldMessenger.of(context), message);
  }

  @override
  Widget build(BuildContext context) {
    final permissionOff = _permissionProblem != null;
    final cameraOn = !permissionOff && _live.state == LiveScannerState.running;
    final shell = _deps.shell;
    // Back closes the result card first (S3-01).
    return PopScope(
      canPop: _result == null || shell.tab != AppTab.scan,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && shell.tab == AppTab.scan) _clearResult();
      },
      child: _buildPage(permissionOff, cameraOn),
    );
  }

  Widget _buildPage(bool permissionOff, bool cameraOn) {
    // S3-08: declare the error in the same scope as the banner that uses it.
    final liveError =
        _live.recognitionError ??
        (_live.serviceUnavailable
            ? const RecognitionException(
                kind: RecognitionErrorKind.unavailable,
                message: 'Live recognition is unavailable.',
              )
            : null);
    return AnnotatedRegion<SystemUiOverlayStyle>(
      // Light status bar icons over the camera.
      value: permissionOff
          ? SystemUiOverlayStyle.dark
          : SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: permissionOff ? Colors.white : AppColors.camera,
        // The live camera fills the whole screen, behind the status bar and
        // the taskbar; the controls float on it.
        extendBody: true,
        body: PinchZoom(
          scanner: _live,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (cameraOn) LiveCameraView(scanner: _live),
              SafeArea(
                child: Column(
                  children: [
                    Align(
                      alignment: Alignment.centerRight,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                        child: _CameraButton(
                          key: const Key('scan.history'),
                          icon: Icons.history,
                          tooltip: 'History',
                          light: permissionOff,
                          onPressed: _openHistory,
                        ),
                      ),
                    ),
                    if (cameraOn && _mode == ScanMode.live && liveError != null)
                      LiveRecognitionErrorBanner(error: liveError),
                    Expanded(
                      child: permissionOff
                          ? _buildPermissionOff()
                          : _buildViewfinder(),
                    ),
                    // Photo / Live on the left (above Profile), Gallery and
                    // Search on the right (above Library); the shutter is
                    // in the taskbar (S3-01).
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          if (cameraOn)
                            ScanModeToggle(mode: _mode, onChanged: _setMode),
                          const Spacer(),
                          Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              _CameraButton(
                                key: const Key('capture.gallery'),
                                icon: Icons.image_outlined,
                                tooltip: 'Gallery',
                                light: permissionOff,
                                onPressed: _busy ? null : _chooseGalleryImport,
                              ),
                              const SizedBox(height: 10),
                              _CameraButton(
                                key: const Key('capture.search'),
                                icon: Icons.search,
                                tooltip: 'Search',
                                light: permissionOff,
                                onPressed: _search,
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        bottomNavigationBar: ScanTaskbar(busy: _busy, onShutter: _capture),
      ),
    );
  }

  Widget _buildViewfinder() {
    final result = _result;
    return LayoutBuilder(
      builder: (context, constraints) {
        return Column(
          children: [
            Expanded(
              child: _live.state == LiveScannerState.running
                  ? Column(
                      children: [
                        // The camera itself fills the page (see build).
                        // The results strip has its own band above the
                        // guide square, so it never covers an album being
                        // framed. The band stays while empty, so the square
                        // does not move when the first result arrives.
                        // Stays while a result card is open, so photos
                        // taken meanwhile can be followed (S3-01).
                        SizedBox(
                          height: liveResultsStripHeight,
                          child: LiveResultsPanel(
                            session: _deps.session,
                            scanner: _live,
                            onOpen: _openLiveResult,
                            onReview: _reviewLiveResult,
                            leading: _photoChips(),
                          ),
                        ),
                        Expanded(
                          child: _FramingArea(
                            result: result,
                            live: true,
                            mode: _mode,
                          ),
                        ),
                      ],
                    )
                  : _FramingArea(result: result),
            ),
            if (result != null)
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: constraints.maxHeight * 0.85,
                ),
                child: ResultCard(
                  key: ObjectKey(result),
                  album: result.album,
                  onAdd: () => startSaveAlbum(
                    context,
                    result.album,
                    ListKind.collection,
                  ),
                  onWishlist: () =>
                      startSaveAlbum(context, result.album, ListKind.wishlist),
                  onClose: _clearResult,
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildPermissionOff() {
    final permanentlyDenied =
        _permissionProblem == CameraCaptureStatus.permissionPermanentlyDenied;
    return EmptyState(
      icon: Icons.photo_camera_outlined,
      title: 'Camera access is off',
      message: permanentlyDenied
          ? 'Allow camera access in your phone settings to scan album '
                'covers. You can still import a photo or search manually.'
          : 'JamSCAN uses the camera to photograph album covers. You can '
                'still import a photo or search manually.',
      actions: [
        if (permanentlyDenied)
          FilledButton(
            onPressed: _openSettings,
            child: const Text('Open settings'),
          )
        else
          FilledButton(
            onPressed: _allowCamera,
            child: const Text('Allow camera access'),
          ),
        OutlinedButton.icon(
          onPressed: _search,
          icon: const Icon(Icons.search),
          label: const Text('Search manually'),
        ),
      ],
    );
  }
}

/// Round button floating on the camera: History (top right), Gallery and
/// Search (bottom right) (S3-01).
class _CameraButton extends StatelessWidget {
  const _CameraButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.light,
    required this.onPressed,
  });

  final IconData icon;
  final String tooltip;
  final bool light;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: tooltip,
      onPressed: onPressed,
      icon: Icon(icon, color: light ? AppColors.inkDeep : Colors.white),
      style: IconButton.styleFrom(
        backgroundColor: light
            ? AppColors.surfaceMuted
            : AppColors.cameraChrome,
        fixedSize: const Size(52, 52),
      ),
    );
  }
}

/// Viewfinder with corner brackets, the captured photo once a match is
/// found, and the hint pill underneath. Shrinks away when the result card
/// needs the space.
class _FramingArea extends StatelessWidget {
  const _FramingArea({
    required this.result,
    this.live = false,
    this.mode = ScanMode.photo,
  });

  final _ScanResult? result;

  /// True when the live preview is shown behind the frame.
  final bool live;
  final ScanMode mode;

  @override
  Widget build(BuildContext context) {
    final result = this.result;

    return LayoutBuilder(
      builder: (context, constraints) {
        final available = constraints.maxHeight;

        if (available < 72 || constraints.maxWidth < 84) {
          return const SizedBox.shrink();
        }

        final showHint = available > 140;
        final maxSide = math
            .min(constraints.maxWidth - 64, 300.0)
            .clamp(0.0, 300.0)
            .toDouble();

        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: LayoutBuilder(
                  builder: (context, frameConstraints) {
                    const inset = 10.0;
                    final side = math
                        .min(maxSide, frameConstraints.maxHeight - 2 * inset)
                        .clamp(0.0, 300.0)
                        .toDouble();

                    if (side < 24) {
                      return const SizedBox.shrink();
                    }

                    return ViewfinderFrame(
                      inset: inset,
                      child: SizedBox.square(
                        dimension: side,
                        child: result == null
                            ? (live ? null : const _LiveFeedPlaceholder())
                            : CoverPhoto(
                                path: result.photoPath,
                                album: result.album,
                                size: side,
                              ),
                      ),
                    );
                  },
                ),
              ),
              if (showHint) ...[
                const SizedBox(height: 14),
                result == null
                    ? _HintPill(
                        label: !live
                            ? 'Fit the album cover inside the frame'
                            : mode == ScanMode.live
                            ? 'Point the camera at album covers'
                            : 'Frame a cover and tap the shutter',
                      )
                    : const _HintPill(label: 'Match found', icon: Icons.check),
              ],
            ],
          ),
        );
      },
    );
  }
}

class _LiveFeedPlaceholder extends StatelessWidget {
  const _LiveFeedPlaceholder();

  @override
  Widget build(BuildContext context) {
    return const Center(
      child: Padding(
        padding: EdgeInsets.all(16),
        child: Text(
          'Tap the shutter to photograph a cover',
          textAlign: TextAlign.center,
          style: TextStyle(color: AppColors.onDarkSecondary, fontSize: 15),
        ),
      ),
    );
  }
}

class _HintPill extends StatelessWidget {
  const _HintPill({required this.label, this.icon});

  final String label;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final icon = this.icon;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
      decoration: BoxDecoration(
        color: AppColors.cameraChrome,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, color: Colors.white, size: 18),
            const SizedBox(width: 8),
          ],
          Flexible(
            child: Text(
              label,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white, fontSize: 15),
            ),
          ),
        ],
      ),
    );
  }
}
