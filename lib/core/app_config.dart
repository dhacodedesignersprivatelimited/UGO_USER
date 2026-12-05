/// Centralized app configuration singleton.
/// Holds API URLs, API keys, default locations - single source of truth.
class AppConfig {
  AppConfig._();

  static final AppConfig _instance = AppConfig._();
  static AppConfig get instance => _instance;

  /// Both rider and driver apps use APP_ENV to select the same backend process.
  /// BASE_API_URL remains available for local or temporary endpoint overrides.
  static String get baseApiUrl {
    const explicitUrl = String.fromEnvironment('BASE_API_URL');
    if (explicitUrl.isNotEmpty) return explicitUrl;
    const environment = String.fromEnvironment('APP_ENV', defaultValue: 'live');
    return environment.toLowerCase() == 'test'
        ? 'https://ugo-api.icacorp.org/test-api'
        : 'https://ugo-api.icacorp.org';
  }

  /// Socket.IO is proxied at the API base path in TEST (for example
  /// `/test-api/socket.io/`). Keep the host and Engine.IO path separate:
  /// passing the API path as the Socket.IO URL makes it a namespace instead.
  static Uri get apiUri => Uri.parse(baseApiUrl);
  static String get socketUrl => apiUri.origin;
  static String get socketPath {
    final prefix = apiUri.path.replaceFirst(RegExp(r'/+$'), '');
    return '${prefix.isEmpty ? '' : prefix}/socket.io/';
  }

  /// Absolute URL for relative upload paths (`uploads/...`).
  static String resolveMediaUrl(String? path) {
    if (path == null || path.isEmpty) return '';
    final t = path.trim();
    if (t.startsWith('http://') || t.startsWith('https://')) return t;
    final base = baseApiUrl.endsWith('/')
        ? baseApiUrl.substring(0, baseApiUrl.length - 1)
        : baseApiUrl;
    final rel = t.startsWith('/') ? t : '/$t';
    return '$base$rel';
  }

  // Google Maps
  static const String googleMapsApiKey =
      'AIzaSyDO0iVw0vItsg45hIDHV3oAu8RB-zcra2Y';

  // Gemini AI Key
  static const String geminiApiKey = 'AIzaSyAwr7Gln5DxZKu7Ngxi0CE3Obaso1J8IxE';

  /// Default map center (Hyderabad)
  static const double defaultLat = 17.385044;
  static const double defaultLng = 78.486671;

  String get imageBaseUrl => '$baseApiUrl/';
  String get apiUrl => baseApiUrl;
}
