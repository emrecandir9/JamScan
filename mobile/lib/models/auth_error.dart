enum AuthError {
  invalidCredentials,
  emailTaken,
  invalidEmail,
  weakPassword,
  missingName,
  nameTooLong,
}

extension AuthErrorMessage on AuthError {
  String get message => switch (this) {
    AuthError.invalidCredentials => 'Incorrect email or password',
    AuthError.emailTaken => 'An account with this email already exists',
    AuthError.invalidEmail => 'Enter a valid email address',
    AuthError.weakPassword => 'Use at least 8 characters',
    AuthError.missingName => 'Enter a display name',
    AuthError.nameTooLong => 'Use no more than 100 characters for your name',
  };
}
