/// The signed-in user. Accounts are simulated locally for now.
class AppUser {
  const AppUser({
    required this.displayName,
    required this.email,
    this.isDemo = false,
  });

  final String displayName;
  final String email;

  /// The built-in demo account, which starts with sample lists and history.
  /// An account registered later with the same email is not the demo.
  final bool isDemo;

  AppUser copyWith({String? displayName}) {
    return AppUser(
      displayName: displayName ?? this.displayName,
      email: email,
      isDemo: isDemo,
    );
  }
}
