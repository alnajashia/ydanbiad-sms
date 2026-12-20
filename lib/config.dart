/// Connection settings for the employee SMS gateway phone.
///
/// Build with your rotated secret key (never commit the key to Git):
/// ```bash
/// flutter build apk --release --dart-define=SMS_GATEWAY_KEY=YOUR_NEW_SECRET_KEY
/// ```
class AppConfig {
  const AppConfig._();

  static const String baseUrl = String.fromEnvironment(
    'API_BASE_URL',
    defaultValue: 'https://ydanbiad-gdlziw.cranl.net/api',
  );

  static const String gatewayKey = String.fromEnvironment(
    'SMS_GATEWAY_KEY',
    defaultValue: '',
  );
}
