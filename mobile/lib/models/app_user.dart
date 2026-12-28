/// Public information about a signed-in profile.
class AppUser {
  const AppUser({
    required this.id,
    required this.displayName,
    required this.email,
    this.isDemo = false,
  });

  final int id;
  final String displayName;
  final String email;

  /// The built-in demo account, which starts with sample lists and history.
  /// An account registered later with the same email is not the demo.
  final bool isDemo;

  AppUser copyWith({String? displayName}) {
    return AppUser(
      id: id,
      displayName: displayName ?? this.displayName,
      email: email,
      isDemo: isDemo,
    );
  }
}
