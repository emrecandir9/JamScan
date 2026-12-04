import 'package:flutter/foundation.dart';

import '../models/app_user.dart';
import '../models/auth_error.dart';

export '../models/auth_error.dart';
import '../services/local_auth_service.dart';

class _Account {
  _Account(this.user, this.password);

  AppUser user;
  final String password;
}

/// Mock authentication state. Accounts live in memory only.
///
/// A guest (no user) can scan and play previews. Saving albums, lists and
/// history need an account (UC-01). Replace with real authentication later;
/// screens only depend on [user], [isSignedIn] and the methods below.
class AuthController extends ChangeNotifier {
  AuthController.mock({bool signedInAsDemo = false}) : _service = null {
    _accounts[demoEmail] = _Account(
      const AppUser(id: 1, displayName: 'Demo Collector', email: demoEmail),
      demoPassword,
    );
    if (signedInAsDemo) {
      _user = _accounts[demoEmail]!.user;
    }
  }
  AuthController.persistent(LocalAuthService service) : _service = service;

  final LocalAuthService? _service;
  bool _operationRunning = false;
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

  Future<AuthError?> signIn({
    required String email,
    required String password,
  }) async {
    final service = _service;
    if (service != null) {
      return _runPersistent(() async {
        final profile = await service.signIn(email: email, password: password);
        return _toAppUser(profile);
      });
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
      });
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

  void signOut() {
    cancelPendingOperation();
    if (_disposed || _user == null) return;
    _user = null;
    notifyListeners();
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
    Future<AppUser?> Function() operation,
  ) async {
    if (_disposed) return AuthError.cancelled;
    if (_operationRunning) return AuthError.busy;

    _operationRunning = true;
    final generation = _generation;

    try {
      final updated = await operation();
      if (_disposed || generation != _generation) {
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
      if (_disposed || generation != _generation) {
        return AuthError.cancelled;
      }
      return AuthError.storageFailure;
    } finally {
      _operationRunning = false;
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
