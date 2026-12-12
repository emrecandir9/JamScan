import 'package:flutter/material.dart';

import '../routing/app_navigation.dart';
import '../state/shell_controller.dart';
import '../theme/app_theme.dart';

/// One destination in a taskbar.
class TaskbarItem {
  const TaskbarItem({
    required this.key,
    required this.label,
    required this.icon,
    required this.onTap,
    this.selected = false,
  });

  final Key key;
  final String label;
  final Widget icon;
  final VoidCallback onTap;
  final bool selected;
}

/// Rounded bottom bar used on every page: a destination on each side and
/// the shutter in the middle (S3-01).
class Taskbar extends StatelessWidget {
  const Taskbar({
    super.key,
    required this.left,
    required this.center,
    required this.right,
    this.color = AppColors.surfaceMuted,
  });

  final TaskbarItem left;
  final Widget center;
  final TaskbarItem right;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: color,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
        border: const Border(top: BorderSide(color: AppColors.divider)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(
            children: [
              Expanded(child: _TaskbarButton(left)),
              Expanded(child: Center(heightFactor: 1, child: center)),
              Expanded(child: _TaskbarButton(right)),
            ],
          ),
        ),
      ),
    );
  }
}

/// The shutter in the middle of the taskbar. On the camera page it takes a
/// photo; on every other page it opens the camera.
class TaskbarShutter extends StatelessWidget {
  const TaskbarShutter({
    super.key,
    required this.label,
    required this.onTap,
    this.busy = false,
  });

  /// Spoken label: "Take photo" or "Scan".
  final String label;
  final VoidCallback? onTap;

  /// Greyed out while a photo is being taken.
  final bool busy;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: label,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          width: 60,
          height: 60,
          padding: const EdgeInsets.all(4),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: AppColors.inkDeep, width: 3),
          ),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: busy ? AppColors.cameraControl : AppColors.inkDeep,
              shape: BoxShape.circle,
            ),
          ),
        ),
      ),
    );
  }
}

class _TaskbarButton extends StatelessWidget {
  const _TaskbarButton(this.item);

  final TaskbarItem item;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: item.selected,
      child: InkWell(
        key: item.key,
        onTap: item.onTap,
        borderRadius: BorderRadius.circular(20),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              AnimatedContainer(
                duration: const Duration(milliseconds: 200),
                width: 60,
                height: 34,
                decoration: BoxDecoration(
                  color: item.selected
                      ? AppColors.surfaceStrong
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(17),
                ),
                child: Center(
                  child: IconTheme(
                    data: const IconThemeData(
                      color: AppColors.inkDeep,
                      size: 26,
                    ),
                    child: item.icon,
                  ),
                ),
              ),
              const SizedBox(height: 4),
              Text(
                item.label,
                style: TextStyle(
                  fontSize: 14,
                  color: AppColors.inkDeep,
                  fontWeight: item.selected ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Taskbar on the camera page: Profile, the shutter, Library (S3-01).
class ScanTaskbar extends StatelessWidget {
  const ScanTaskbar({super.key, required this.onShutter, this.busy = false});

  final VoidCallback onShutter;

  /// True while a photo is being taken.
  final bool busy;

  @override
  Widget build(BuildContext context) {
    return Taskbar(
      // The live camera shows through: it runs behind the taskbar.
      color: AppColors.surfaceMuted.withValues(alpha: 0.85),
      left: TaskbarItem(
        key: const Key('taskbar.profile'),
        label: 'Profile',
        icon: const Icon(Icons.person_outline),
        onTap: () => AppNav.switchTab(context, AppTab.profile),
      ),
      center: TaskbarShutter(
        key: const Key('capture.shutter'),
        label: 'Take photo',
        busy: busy,
        onTap: busy ? null : onShutter,
      ),
      right: TaskbarItem(
        key: const Key('taskbar.library'),
        label: 'Library',
        icon: const Icon(Icons.view_week_outlined),
        onTap: () => AppNav.switchTab(context, AppTab.library),
      ),
    );
  }
}

/// Taskbar on all other pages: Profile, the shutter (opens the camera),
/// Library.
class MainTaskbar extends StatelessWidget {
  const MainTaskbar({super.key, required this.current});

  /// The highlighted destination.
  final AppTab current;

  @override
  Widget build(BuildContext context) {
    return Taskbar(
      left: TaskbarItem(
        key: const Key('taskbar.profile'),
        label: 'Profile',
        icon: const Icon(Icons.person_outline),
        selected: current == AppTab.profile,
        onTap: () => AppNav.switchTab(context, AppTab.profile),
      ),
      center: TaskbarShutter(
        key: const Key('taskbar.scan'),
        label: 'Scan',
        onTap: () => AppNav.switchTab(context, AppTab.scan),
      ),
      right: TaskbarItem(
        key: const Key('taskbar.library'),
        label: 'Library',
        icon: const Icon(Icons.view_week_outlined),
        selected: current == AppTab.library,
        onTap: () => AppNav.switchTab(context, AppTab.library),
      ),
    );
  }
}
