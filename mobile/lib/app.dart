import 'package:flutter/material.dart';

import 'app_scope.dart';
import 'models/auth_error.dart';
import 'routing/app_routes.dart';
import 'theme/app_theme.dart';

class JamScanApp extends StatefulWidget {
  const JamScanApp({super.key, this.dependencies});

  /// The app takes ownership of these dependencies and disposes them.
  final AppDependencies? dependencies;

  @override
  State<JamScanApp> createState() => _JamScanAppState();
}

class _JamScanAppState extends State<JamScanApp> with WidgetsBindingObserver {
  final _messenger = GlobalKey<ScaffoldMessengerState>();
  String? _lastPlayerError;
  late final AppDependencies _dependencies;
  late Future<AuthError?> _initialization;

  @override
  void initState() {
    super.initState();
    _dependencies = widget.dependencies ?? AppDependencies();
    _initialization = _dependencies.auth.initialize();
    WidgetsBinding.instance.addObserver(this);
    _dependencies.player.addListener(_onPlayerChanged);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _dependencies.player.removeListener(_onPlayerChanged);
    _dependencies.dispose();
    super.dispose();
  }

  void _onPlayerChanged() {
    final error = _dependencies.player.error;
    if (error != null && error != _lastPlayerError) {
      _messenger.currentState?.showSnackBar(SnackBar(content: Text(error)));
    }
    _lastPlayerError = error;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _dependencies.player.pause();
  }

  void _retryInitialization() {
    setState(() {
      _initialization = _dependencies.auth.initialize();
    });
  }

  Widget _startupScreen({required bool failed}) {
    return MaterialApp(
      key: const ValueKey('startup.app'),
      title: 'JamSCAN',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(),
      home: Scaffold(
        body: SafeArea(
          child: Center(
            child: failed
                ? Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text(
                          'Could not open your local account.',
                          key: Key('startup.error'),
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 12),
                        const Text(
                          'Your saved data has not been deleted. Please try again.',
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 24),
                        FilledButton(
                          key: const Key('startup.retry'),
                          onPressed: _retryInitialization,
                          child: const Text('Try again'),
                        ),
                      ],
                    ),
                  )
                : const Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      CircularProgressIndicator(key: Key('startup.loading')),
                      SizedBox(height: 16),
                      Text('Opening JamSCAN…'),
                    ],
                  ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AppScope(
      dependencies: _dependencies,
      child: FutureBuilder<AuthError?>(
        future: _initialization,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return _startupScreen(failed: false);
          }

          if (snapshot.hasError || snapshot.data != null) {
            return _startupScreen(failed: true);
          }

          return MaterialApp(
            key: const ValueKey('ready.app'),
            title: 'JamSCAN',
            scaffoldMessengerKey: _messenger,
            debugShowCheckedModeBanner: false,
            theme: AppTheme.light(),
            initialRoute: AppRoutes.shell,
            onGenerateRoute: AppRouter.onGenerateRoute,
          );
        },
      ),
    );
  }
}
