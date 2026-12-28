import 'dart:async';
import 'package:http/http.dart' as http;

/// Spaces search requests across the rider's location search screens.
class HyderabadPlacesClient {
  static DateTime? _nextRequest;

  static Future<http.Response?> get(Uri uri, {required bool Function() isCurrent}) async {
    if (!isCurrent()) return null;
    final now = DateTime.now();
    final start = _nextRequest != null && _nextRequest!.isAfter(now) ? _nextRequest! : now;
    _nextRequest = start.add(const Duration(milliseconds: 300));
    if (start.isAfter(now)) await Future<void>.delayed(start.difference(now));
    if (!isCurrent()) return null;
    return http.get(uri).timeout(const Duration(seconds: 8));
  }
}
