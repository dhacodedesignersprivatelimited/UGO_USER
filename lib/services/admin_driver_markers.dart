import 'dart:async';
import 'dart:ui' as ui;
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:http/http.dart' as http;
import '/backend/api_requests/api_calls.dart';
import '/core/app_config.dart';

/// Driver map icons are managed per vehicle category in the admin panel.
class AdminDriverMarkers {
  static Map<int, BitmapDescriptor> _icons = {};
  static DateTime? _loadedAt;
  static Future<Map<int, BitmapDescriptor>>? _loading;

  static Future<Map<int, BitmapDescriptor>> load() {
    final time = _loadedAt;
    if (time != null && DateTime.now().difference(time) < const Duration(minutes: 1)) {
      return Future.value(_icons);
    }
    return _loading ??= _fetch().whenComplete(() => _loading = null);
  }

  /// A dedicated user-map image takes precedence. Existing categories can
  /// still use their legacy marker or category image until one is uploaded.
  static String markerPathForType(Map<dynamic, dynamic> type) {
    for (final field in ['driver_marker_icon', 'image']) {
      final value = type[field]?.toString().trim() ?? '';
      if (value.isNotEmpty) return value;
    }
    return '';
  }

  static Future<Map<int, BitmapDescriptor>> _fetch() async {
    try {
      final response = await GetVehicleTypesCall.call(available: false);
      if (!response.succeeded) return _icons;
      final types = GetVehicleTypesCall.vehicles(response.jsonBody) ?? [];
      final next = <int, BitmapDescriptor>{};
      await Future.wait(types.whereType<Map>().map((type) async {
        final id = int.tryParse(type['id']?.toString() ?? '');
        final path = markerPathForType(type);
        if (id == null || path.isEmpty) return;
        try {
          var image = await http.get(Uri.parse(AppConfig.resolveMediaUrl(path)))
              .timeout(const Duration(seconds: 10));
          // Older admin uploads were stored under images while their URLs
          // referenced vehicle_types. Keep those uploaded markers usable.
          final uri = Uri.tryParse(path);
          if (image.statusCode == 404 && uri != null && !uri.hasScheme &&
              uri.path.startsWith('/uploads/vehicle_types/') &&
              uri.pathSegments.length == 3) {
            final legacyPath = '/uploads/images/${uri.pathSegments.last}';
            image = await http.get(Uri.parse(AppConfig.resolveMediaUrl(legacyPath)))
                .timeout(const Duration(seconds: 10));
          }
          if (image.statusCode == 200 && image.bodyBytes.isNotEmpty) {
            final buffer = await ui.ImmutableBuffer.fromUint8List(image.bodyBytes);
            try {
              final descriptor = await ui.ImageDescriptor.encoded(buffer);
              try {
                // Keep uploaded markers within 40 logical pixels, preserving
                // their aspect ratio regardless of the original image size.
                next[id] = BitmapDescriptor.bytes(image.bodyBytes,
                    width: descriptor.width >= descriptor.height ? 40 : null,
                    height: descriptor.height > descriptor.width ? 40 : null);
              } finally {
                descriptor.dispose();
              }
            } finally {
              buffer.dispose();
            }
          }
        } catch (_) {
          // A missing admin image uses the map's standard marker.
        }
      }));
      _icons = next;
      _loadedAt = DateTime.now();
    } catch (_) {
      // Retry on the next refresh if the catalog is unavailable.
    }
    return _icons;
  }

  static BitmapDescriptor forType(Map<int, BitmapDescriptor> icons, dynamic id) {
    final key = int.tryParse(id?.toString() ?? '');
    return icons[key] ??
        BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueOrange);
  }
}
