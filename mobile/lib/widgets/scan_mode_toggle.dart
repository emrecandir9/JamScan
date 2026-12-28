import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// How the scan page finds albums (S3-01).
enum ScanMode {
  /// The default: the user photographs covers with the shutter, and each
  /// photo is identified in the background.
  photo,

  /// The camera is analysed continuously and albums are listed as found.
  live,
}

/// Photo / Live switch at the bottom left of the camera page, like the
/// mode labels of a camera app.
class ScanModeToggle extends StatelessWidget {
  const ScanModeToggle({
    super.key,
    required this.mode,
    required this.onChanged,
  });

  final ScanMode mode;
  final ValueChanged<ScanMode> onChanged;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: AppColors.cameraChrome.withValues(alpha: 0.85),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _Segment(
            key: const Key('scan.mode.photo'),
            label: 'Photo',
            icon: Icons.photo_camera_outlined,
            selected: mode == ScanMode.photo,
            onTap: () => onChanged(ScanMode.photo),
          ),
          _Segment(
            key: const Key('scan.mode.live'),
            label: 'Live',
            icon: Icons.videocam_outlined,
            selected: mode == ScanMode.live,
            onTap: () => onChanged(ScanMode.live),
          ),
        ],
      ),
    );
  }
}

class _Segment extends StatelessWidget {
  const _Segment({
    super.key,
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final foreground = selected ? AppColors.inkDeep : Colors.white;
    return Semantics(
      button: true,
      selected: selected,
      label: '$label mode',
      excludeSemantics: true,
      child: Material(
        color: selected ? Colors.white : Colors.transparent,
        borderRadius: BorderRadius.circular(17),
        child: InkWell(
          borderRadius: BorderRadius.circular(17),
          onTap: onTap,
          child: ConstrainedBox(
            // Comfortable touch target despite the small look.
            constraints: const BoxConstraints(minHeight: 34, minWidth: 76),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(icon, size: 16, color: foreground),
                  const SizedBox(width: 6),
                  Text(
                    label,
                    style: TextStyle(
                      color: foreground,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
