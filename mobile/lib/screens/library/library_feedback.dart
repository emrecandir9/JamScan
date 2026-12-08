import 'package:flutter/material.dart';

import '../../app_scope.dart';
import '../../state/auth_controller.dart';

import '../../state/library_store.dart';

Future<T?> libraryAction<T>(
  BuildContext context,
  Future<T> Function() action,
) async {
  try {
    return await action();
  } on LibraryFailure catch (error) {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(error.message)));
    }
    return null;
  }
}

class LibraryStatus extends StatelessWidget {
  const LibraryStatus({super.key, required this.library});
  final LibraryStore library;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(24),
    child: Center(
      child: library.isLoading
          ? const CircularProgressIndicator(key: Key('library.loading'))
          : Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(library.error ?? 'Library unavailable'),
                TextButton(
                  onPressed: library.reload,
                  child: const Text('Try again'),
                ),
              ],
            ),
    ),
  );
}

/// A dialog opened for one account cannot remain editable for another.
class LibraryProfileGuard extends StatefulWidget {
  const LibraryProfileGuard({super.key, required this.child});
  final Widget child;
  @override
  State<LibraryProfileGuard> createState() => _LibraryProfileGuardState();
}

class _LibraryProfileGuardState extends State<LibraryProfileGuard> {
  AuthController? _auth;
  int? _owner;
  bool _changed = false;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_auth == null) {
      _auth = AppScope.of(context).auth;
      _owner = _auth!.user?.id;
      _auth!.addListener(_check);
    }
  }

  void _check() {
    if (!_changed && _auth!.user?.id != _owner) {
      setState(() => _changed = true);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && ModalRoute.of(context)?.isCurrent == true) {
          Navigator.of(context).pop();
        }
      });
    }
  }

  @override
  void dispose() {
    _auth?.removeListener(_check);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _changed ? const SizedBox.shrink() : widget.child;
}
