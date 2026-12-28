import 'package:flutter_test/flutter_test.dart';
import 'package:ugouser/services/admin_driver_markers.dart';

void main() {
  test('user map marker is independent of the category card icon', () {
    expect(AdminDriverMarkers.markerPathForType({
      'image': '/category.png',
      'driver_marker_icon': '/marker.png',
    }), '/marker.png');
  });
  test('existing categories retain a usable image fallback', () {
    expect(AdminDriverMarkers.markerPathForType({
      'driver_marker_icon': '/legacy.png',
      'image': '/category.png',
    }), '/legacy.png');
    expect(AdminDriverMarkers.markerPathForType({'image': '/category.png'}),
        '/category.png');
    expect(AdminDriverMarkers.markerPathForType({}), '');
  });
}
