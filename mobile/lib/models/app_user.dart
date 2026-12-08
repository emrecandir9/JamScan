/// Public information about a signed-in profile.
class AppUser {
  const AppUser({
    required this.id,
    required this.displayName,
    required this.email,
  });

  final int id;
  final String displayName;
  final String email;

  AppUser copyWith({String? displayName}) {
    return AppUser(
      id: id,
      displayName: displayName ?? this.displayName,
      email: email,
    );
  }
}
