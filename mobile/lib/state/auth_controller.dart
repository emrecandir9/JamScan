import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/app_user.dart';
import '../models/auth_error.dart';

import '../services/local_auth_service.dart';
import '../services/local_session_service.dart';

export '../models/auth_error.dart';

class _Account {
  _Account(this.user, this.password);

  AppUser user;
  final String password;
}

/// Authentication state backed by local storage in the application.
/// The explicit mock constructor supports existing demo-based tests.
class AuthController extends ChangeNotifier {
  AuthController.mock({bool signedInAsDemo = false})
    : _service = null,
      _sessions = null {
    _accounts[demoEmail] = _Account(
      const AppUser(
        id: 1,
        displayName: 'Demo Collector',
        email: demoEmail,
        isDemo: true,
      ),
      demoPassword,
    );
    if (signedInAsDemo) {
      _user = _accounts[demoEmail]!.user;
    }
  }
  AuthController.persistent(
    LocalAuthService service, {
    LocalSessionService? sessions,
  }) : _service = service,
       // ignore: prefer_initializing_formals
       _sessions = sessions;

  final LocalAuthService? _service;
  final LocalSessionService? _sessions;
  bool _operationRunning = false;
  Completer<void>? _operationDone;
  bool _signingOut = false;
  bool _disposed = false;
  int _generation = 0;

  static const demoEmail = 'demo@jamscan.app';
  static const demoPassword = 'jamscan123';
  static const minPasswordLength = 8;

  final Map<String, _Account> _accounts = {};
  int _nextUserId = 2;
  AppUser? _user;

  AppUser? get user => _user;
  bool get isSignedIn => _user != null;

  /// Whether the built-in demo account can be used to sign in. It only
  /// exists with mock accounts, and is gone once deleted from Settings, so
  /// its credentials are not shown otherwise.
  bool get hasDemoAccount => _accounts[demoEmail]?.user.isDemo ?? false;

  /// Authentication state backed by local storage in the application.
  /// The explicit mock constructor supports existing demo-based tests.
  Future<AuthError?> initialize() async {
    final sessions = _sessions;
    if (sessions == null) return null;

    return _runPersistent(() async {
      final profile = await sessions.restore();
      return profile == null ? null : _toAppUser(profile);
    });
  }

  Future<AuthError?> signIn({
    required String email,
    required String password,
  }) async {
    final service = _service;
    if (service != null) {
      return _runPersistent(() async {
        final profile = await service.signIn(email: email, password: password);
        return _toAppUser(profile);
      }, createSession: true);
    }
    final account = _accounts[_normalise(email)];
    if (account == null || account.password != password) {
      return AuthError.invalidCredentials;
    }
    _user = account.user;
    notifyListeners();
    return null;
  }

  Future<AuthError?> register({
    required String displayName,
    required String email,
    required String password,
  }) async {
    final service = _service;
    if (service != null) {
      return _runPersistent(() async {
        final profile = await service.register(
          displayName: displayName,
          email: email,
          password: password,
        );
        return _toAppUser(profile);
      }, createSession: true);
    }
    final name = displayName.trim();
    final key = _normalise(email);
    if (name.isEmpty) {
      return AuthError.missingName;
    }
    if (name.length > 100) {
      return AuthError.nameTooLong;
    }
    if (!_looksLikeEmail(key)) {
      return AuthError.invalidEmail;
    }
    if (password.length < minPasswordLength) {
      return AuthError.weakPassword;
    }
    if (_accounts.containsKey(key)) {
      return AuthError.emailTaken;
    }
    final account = _Account(
      AppUser(id: _nextUserId++, displayName: name, email: key),
      password,
    );
    _accounts[key] = account;
    _user = account.user;
    notifyListeners();
    return null;
  }

  Future<AuthError?> updateDisplayName(String displayName) async {
    final current = _user;
    if (current == null) return AuthError.invalidCredentials;

    final service = _service;
    if (service != null) {
      return _runPersistent(() async {
        final profile = await service.updateDisplayName(
          userId: current.id,
          displayName: displayName,
        );
        return _toAppUser(profile);
      });
    }

    final name = displayName.trim();
    if (name.isEmpty) return AuthError.missingName;
    if (name.length > 100) return AuthError.nameTooLong;

    final updated = current.copyWith(displayName: name);
    _accounts[current.email]?.user = updated;
    _user = updated;
    notifyListeners();
    return null;
  }

  Future<AuthError?> deleteAccount() async {
    final current = _user;
    if (current == null) return AuthError.invalidCredentials;

    final service = _service;
    if (service != null) {
      return _runPersistent(() async {
        await service.deleteAccount(current.id);

        // The database profile has been deleted, even if secure cleanup fails.
        _user = null;
        if (!_disposed) notifyListeners();

        final sessions = _sessions;
        if (sessions != null) {
          await sessions.end();
        }
        return null;
      });
    }

    _accounts.remove(current.email);
    _user = null;
    notifyListeners();
    return null;
  }

  /// Prevents a pending result from signing in after cancellation or logout.
  void cancelPendingOperation() {
    _generation++;
  }

  Future<AuthError?> _runPersistent(
    Future<AppUser?> Function() operation, {
    bool createSession = false,
  }) async {
    if (_disposed) return AuthError.cancelled;
    if (_operationRunning || _signingOut) return AuthError.busy;

    _operationRunning = true;
    final done = Completer<void>();
    _operationDone = done;
    final generation = _generation;
    var sessionStarted = false;

    try {
      final updated = await operation();

      if (_disposed || generation != _generation) {
        return AuthError.cancelled;
      }

      final sessions = _sessions;
      if (createSession && sessions != null && updated != null) {
        // A replacement session may revoke the previous account's session.
        // Do not retain that account in the UI if replacement fails.
        _user = null;
        notifyListeners();

        sessionStarted = true;
        await sessions.start(updated.id);
      }

      if (_disposed || generation != _generation) {
        if (sessionStarted) {
          await _sessions!.end();
        }
        return AuthError.cancelled;
      }

      _user = updated;
      notifyListeners();
      return null;
    } on AuthFailure catch (failure) {
      if (_disposed || generation != _generation) {
        return AuthError.cancelled;
      }
      return failure.error;
    } on Exception {
      if (sessionStarted) {
        try {
          await _sessions!.end();
        } on Exception {
          // Report failure rather than claiming the session was saved
          // or successfully revoked.
        }
      }
      return AuthError.storageFailure;
    } finally {
      _operationRunning = false;
      _operationDone = null;
      done.complete();
    }
  }

  Future<AuthError?> signOut() async {
    if (_disposed) return AuthError.cancelled;
    if (_signingOut) return AuthError.busy;

    _signingOut = true;
    cancelPendingOperation();

    // Remove account data from view immediately.
    if (_user != null) {
      _user = null;
      notifyListeners();
    }

    try {
      // Let pending login/registration finish its cancellation cleanup.
      final operation = _operationDone;
      if (operation != null) {
        await operation.future;
      }

      final sessions = _sessions;
      if (sessions != null) {
        await sessions.end();
      }
      return null;
    } on Exception {
      return AuthError.storageFailure;
    } finally {
      _signingOut = false;
    }
  }

  static AppUser _toAppUser(AuthenticatedProfile profile) {
    return AppUser(
      id: profile.id,
      displayName: profile.displayName,
      email: profile.email,
    );
  }

  @override
  void dispose() {
    _disposed = true;
    cancelPendingOperation();
    super.dispose();
  }

  static String _normalise(String email) => email.trim().toLowerCase();

  static bool _looksLikeEmail(String email) {
    return RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(email);
  }
}
