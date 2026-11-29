import 'package:flutter/material.dart';

import '../../app_scope.dart';
import '../../routing/app_navigation.dart';
import '../../services/gallery_import_service.dart';
import '../../widgets/common.dart';
import '../../widgets/sign_in_prompt.dart';

/// Picks a shelf video from the gallery and opens video import. Guests are
/// asked to sign in first, since imported records go into a collection.
Future<void> startVideoImport(BuildContext context) async {
  final deps = AppScope.of(context);
  if (!deps.auth.isSignedIn) {
    final signedIn = await showSignInPrompt(
      context,
      title: 'Sign in to import your shelf',
      message:
          'Records from a shelf video go into one of your collections, '
          'so video import needs an account.',
    );
    if (!signedIn || !context.mounted) return;
  }

  final result = await deps.gallery.importVideo();
  if (!context.mounted) return;
  switch (result.status) {
    case GalleryImportStatus.selected:
      await AppNav.importVideo(context, result.image!.path);
    case GalleryImportStatus.cancelled:
      break;
    case GalleryImportStatus.failed:
      showAppSnackBar(
        ScaffoldMessenger.of(context),
        'Could not import the video. Please try again.',
      );
  }
}
