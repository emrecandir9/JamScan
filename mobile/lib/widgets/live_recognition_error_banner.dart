import 'package:flutter/material.dart';

import '../services/recognition_error.dart';

/// Non-blocking feedback for live recognition failures.
///
/// The camera preview and manual recognition actions remain usable
/// while the live scanner waits for another eligible frame.
class LiveRecognitionErrorBanner extends StatelessWidget {
  const LiveRecognitionErrorBanner({super.key, required this.error});

  final RecognitionException error;

  String get _message => switch (error.kind) {
    RecognitionErrorKind.connection =>
      'Retrying automatically when the connection is available.',
    RecognitionErrorKind.timeout => 'Recognition will retry automatically.',
    RecognitionErrorKind.rateLimited => 'Waiting before sending another frame.',
    RecognitionErrorKind.unavailable => 'Recognition will retry automatically.',
    RecognitionErrorKind.serverError => 'Recognition will retry automatically.',
    RecognitionErrorKind.invalidImage => 'Trying another camera frame.',
    RecognitionErrorKind.invalidResponse =>
      'Waiting for another recognition response.',
    RecognitionErrorKind.requestRejected =>
      'Live recognition could not process the request.',
    RecognitionErrorKind.unknown => 'Recognition will try again automatically.',
  };

  IconData get _icon => switch (error.kind) {
    RecognitionErrorKind.connection => Icons.wifi_off_rounded,
    RecognitionErrorKind.timeout => Icons.timer_outlined,
    RecognitionErrorKind.rateLimited => Icons.hourglass_bottom_rounded,
    RecognitionErrorKind.invalidImage => Icons.broken_image_outlined,
    _ => Icons.error_outline_rounded,
  };

  @override
  Widget build(BuildContext context) {
    return Semantics(
      liveRegion: true,
      container: true,
      child: Container(
        key: const Key('liveRecognition.errorBanner'),
        margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: const Color(0xE6262626),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: Colors.amber.withValues(alpha: 0.6)),
        ),
        child: Row(
          children: [
            Icon(_icon, color: Colors.amber, size: 23),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    error.userTitle,
                    key: const Key('liveRecognition.errorTitle'),
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                      fontSize: 13,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    _message,
                    key: const Key('liveRecognition.errorMessage'),
                    style: const TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
