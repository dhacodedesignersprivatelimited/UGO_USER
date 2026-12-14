/// Centralized app configuration singleton.
/// Holds API URLs, API keys, default locations - single source of truth.
class AppConfig {
  AppConfig._();

  static final AppConfig _instance = AppConfig._();
  static AppConfig get instance => _instance;

  /// Rider and driver releases use the new aaPanel Live API origin.
  /// This keeps their ride writes on the same backend/database used by admin.
  static const String baseApiUrl = 'https://ugotaxi.in';

  /// Keep the Socket.IO host and Engine.IO path separate.
  static Uri get apiUri => Uri.parse(baseApiUrl);
  static String get socketUrl => apiUri.origin;
  static String get socketPath => '/socket.io/';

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
