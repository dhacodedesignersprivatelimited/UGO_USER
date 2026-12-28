import '/app_state.dart';
import '../flutter_flow/flutter_flow_theme.dart';
import '/flutter_flow/flutter_flow_google_map.dart'
    show GoogleMapStyle, googleMapStyleStrings;
import '/flutter_flow/flutter_flow_util.dart' hide LatLng;
import '/backend/api_requests/api_calls.dart';
import '/index.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:google_fonts/google_fonts.dart';

import 'auto_book_model.dart';
export 'auto_book_model.dart';

// Component imports
import '/components/searching_ride_component.dart';
import '/components/driver_details_component.dart';
import '/components/ride_cancelled_component.dart';
import '/components/ridecomplet_widget.dart';
import '/ride_request/ride_location_patch_sheet.dart';
import 'package:socket_io_client/socket_io_client.dart' as IO;
import 'package:url_launcher/url_launcher.dart';
import 'package:geolocator/geolocator.dart';
import '/ride_session.dart';
import '/core/app_config.dart';
import '/services/admin_driver_markers.dart';
import 'package:go_router/go_router.dart';

/// In-app ride request / trip UI. Prefer navigating via [RideRequestScreen.routeName];
/// [routeName] / [routePath] remain valid aliases (same screen via router builder).
class AutoBookWidget extends StatefulWidget {
  const AutoBookWidget({
    super.key,
    required this.rideId,
    this.initialRideStatus,
    this.totalDistanceKm,
    this.totalDuration,
  });

  final int rideId;
  final String? initialRideStatus;
  final double? totalDistanceKm;
  final String? totalDuration;

  static String routeName = 'auto-book';
  static String routePath = '/autoBook';

  @override
  State<AutoBookWidget> createState() => _AutoBookWidgetState();
}

class _AutoBookWidgetState extends State<AutoBookWidget>
    with TickerProviderStateMixin {
  // ============================================================================
  // STATE VARIABLES
  // ============================================================================
  late AutoBookModel _model;
  final scaffoldKey = GlobalKey<ScaffoldState>();

  static const Color primaryColor = Color(0xFFFF7B10);

  // Socket & API
  IO.Socket? socket;
  String get _baseUrl => AppConfig.baseApiUrl;

  // Data Storage
  List<dynamic> ridesCache = [];
  Map<String, dynamic>? driverDetails;

  // State Flags
  bool isLoadingDriver = false;
  bool _isCancelling = false;
  bool _isRebooking = false;
  bool _userInitiatedCancel = false;
  bool _cancelledByDriver = false;
  String? _rideOtp;

  /// Search ended with nobody accepting (no_driver_available / expired / rejected /
  /// ride_expired). Shown as "No drivers available right now — Try Again" on the
  /// cancelled sheet instead of leaving the rider on the search spinner.
  bool _noDriversAvailable = false;

  /// REST status poll while the socket is down (pauses itself while connected).
  Timer? _statusPollTimer;
  bool _statusPollInFlight = false;
  String? _lastProcessedRawStatus;

  // Decline / extra fare tracking
  int _declineCount = 0;
  int _totalDriversNotified = 0;
  double _estimatedFare = 0;
  double _extraFare = 0;

  /// Backend `no_driver_found` socket (30s no-accept nudge).
  String? _noDriverNudgeMessage;
  double? _serverSuggestedExtra;

  bool _completionSheetShown = false;

  // UI Status
  String _rideStatus = 'searching';

  // Timer
  Timer? _searchTimer;
  int _searchSeconds = 0;
  Timer? _distanceUpdateTimer;
  Timer? _rideCheckTimer;
  Timer? _nearbyDriversTimer;
  Timer? _approachRouteTimer;
  Timer? _routeRefreshDebounce;
  bool _rideCheckShown = false;

  // Distance tracking
  double? _currentRemainingDistance;
  bool _liveRouteInFlight = false;
  DateTime? _lastLiveRouteRequest;
  DateTime? _liveRouteCalculatedAt;
  DateTime? _liveRouteExpiresAt;
  String? _liveEtaText;
  double? _totalRoadDistanceKm;

  // Map (like avaliable_options)
  GoogleMapController? _mapController;
  Set<Marker> _markers = {};
  Set<Polyline> _polylines = {};

  // Status Constants
  static const STATUS_SEARCHING = 'searching';
  static const STATUS_ACCEPTED = 'accepted';
  static const STATUS_ARRIVING = 'arriving';
  static const STATUS_PICKED_UP =
      'picked_up'; // Used for 'started'/'in_progress'
  static const STATUS_COMPLETED = 'completed';
  static const STATUS_CANCELLED = 'cancelled';

  /// Backend statuses meaning "search over, nobody accepted" (any case).
  static const _NO_DRIVER_STATUSES = <String>{
    'expired',
    'no_driver_available',
    'no_drivers_available',
    'rejected',
  };

  // ============================================================================
  // INITIALIZATION
  // ============================================================================
  @override
  void initState() {
    super.initState();
    print('🚀 AutoBookWidget: initState - Ride ID: ${widget.rideId}');
    _model = createModel(context, () => AutoBookModel());

    // Initialize with passed values if available
    _totalRoadDistanceKm = widget.totalDistanceKm;
    _liveEtaText = widget.totalDuration;

    // 1. Initialize Status from Constructor (if available) to avoid "Searching" flash
    if (widget.initialRideStatus != null) {
      _mapInitialStatus(widget.initialRideStatus!);
    }

    // 2. Start Timers & Socket
    _startSearchTimer();
    _startNearbyDriversTimer();
    _initializeSocket();
    _startStatusPollFallback();

    // 3. ✅ CRITICAL: Always fetch fresh status on load
    _fetchInitialRideStatus();

    // 4. Ensure total road distance is fetched
    _ensureTotalRoadDistance();

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _isPrePickupTracking) _startApproachRouteTimer();
      if (mounted && _rideStatus == STATUS_PICKED_UP) {
        _updateRemainingDistance();
        _startDistanceUpdateTimer();
      }
    });
  }

  Future<void> _ensureTotalRoadDistance() async {
    if (_totalRoadDistanceKm != null || ridesCache.isEmpty) return;
    final bookedDistance = double.tryParse(
      ridesCache.first['ride_distance_km']?.toString() ?? '',
    );
    if (bookedDistance != null && bookedDistance > 0 && mounted) {
      setState(() => _totalRoadDistanceKm = bookedDistance);
    }
    // Wait for the booking payload if it has not arrived. A separate Directions
    // request could select a different route than the booked Google route.
  }

  List<LatLng> _decodePolyline(String encoded) {
    List<LatLng> poly = [];
    int index = 0, len = encoded.length;
    int lat = 0, lng = 0;
    while (index < len) {
      int b, shift = 0, result = 0;
      do {
        b = encoded.codeUnitAt(index++) - 63;
        result |= (b & 0x1f) << shift;
        shift += 5;
      } while (b >= 0x20);
      int dlat = ((result & 1) != 0 ? ~(result >> 1) : (result >> 1));
      lat += dlat;
      shift = 0;
      result = 0;
      do {
        b = encoded.codeUnitAt(index++) - 63;
        result |= (b & 0x1f) << shift;
        shift += 5;
      } while (b >= 0x20);
      int dlng = ((result & 1) != 0 ? ~(result >> 1) : (result >> 1));
      lng += dlng;
      poly.add(LatLng(lat / 1E5, lng / 1E5));
    }
    return poly;
  }

  static const double _minBoundsSpan = 0.004;

  void _animateCameraToBounds(List<LatLng> points, {double paddingPx = 100}) {
    if (points.isEmpty || _mapController == null) return;
    final valid = points
        .where((p) => p.latitude.abs() > 1e-6 || p.longitude.abs() > 1e-6)
        .toList();
    if (valid.isEmpty) return;

    if (valid.length == 1) {
      _mapController!.animateCamera(
        CameraUpdate.newLatLngZoom(valid.first, 15),
      );
      return;
    }

    double minLat = valid.first.latitude, maxLat = valid.first.latitude;
    double minLng = valid.first.longitude, maxLng = valid.first.longitude;
    for (final point in valid) {
      if (point.latitude < minLat) minLat = point.latitude;
      if (point.latitude > maxLat) maxLat = point.latitude;
      if (point.longitude < minLng) minLng = point.longitude;
      if (point.longitude > maxLng) maxLng = point.longitude;
    }

    double latPad = (maxLat - minLat) * 0.15;
    double lngPad = (maxLng - minLng) * 0.15;
    if (maxLat - minLat < _minBoundsSpan) {
      latPad = _minBoundsSpan / 2;
      minLat -= latPad;
      maxLat += latPad;
    } else {
      minLat -= latPad;
      maxLat += latPad;
    }
    if (maxLng - minLng < _minBoundsSpan) {
      lngPad = _minBoundsSpan / 2;
      minLng -= lngPad;
      maxLng += lngPad;
    } else {
      minLng -= lngPad;
      maxLng += lngPad;
    }

    try {
      _mapController!.animateCamera(
        CameraUpdate.newLatLngBounds(
          LatLngBounds(
            southwest: LatLng(minLat, minLng),
            northeast: LatLng(maxLat, maxLng),
          ),
          paddingPx,
        ),
      );
    } catch (e) {
      debugPrint('Camera bounds failed, falling back to zoom: $e');
      _mapController!.animateCamera(
        CameraUpdate.newLatLngZoom(
          LatLng((minLat + maxLat) / 2, (minLng + maxLng) / 2),
          12,
        ),
      );
    }
  }

  /// Fits camera to driver + pickup (pre-trip) or pickup + drop + driver (in-trip).
  void _fitMapToRideContext() {
    final appState = FFAppState();
    final pts = <LatLng>[];

    void addPickup() {
      final la = appState.pickupLatitude;
      final ln = appState.pickupLongitude;
      if (la != null && ln != null) pts.add(LatLng(la, ln));
    }

    void addDrop() {
      var dLat = appState.dropLatitude;
      var dLng = appState.dropLongitude;
      if ((dLat == null || dLng == null) && ridesCache.isNotEmpty) {
        dLat =
            double.tryParse(ridesCache[0]['drop_latitude']?.toString() ?? '');
        dLng =
            double.tryParse(ridesCache[0]['drop_longitude']?.toString() ?? '');
      }
      if (dLat != null && dLng != null) pts.add(LatLng(dLat, dLng));
    }

    void addDriver() {
      if (ridesCache.isEmpty) return;
      final ride = ridesCache[0];
      final dLat = double.tryParse(ride['driver_latitude']?.toString() ?? '');
      final dLng = double.tryParse(ride['driver_longitude']?.toString() ?? '');
      if (dLat != null && dLng != null) pts.add(LatLng(dLat, dLng));
    }

    if (_rideStatus == STATUS_ACCEPTED || _rideStatus == STATUS_ARRIVING) {
      addDriver();
      addPickup();
    } else if (_rideStatus == STATUS_PICKED_UP) {
      addPickup();
      addDrop();
      addDriver();
    } else if (_rideStatus == STATUS_SEARCHING) {
      addPickup();
      addDrop();
    } else {
      addPickup();
      addDrop();
      addDriver();
    }

    if (pts.isEmpty) {
      final la = appState.pickupLatitude ?? AppConfig.defaultLat;
      final ln = appState.pickupLongitude ?? AppConfig.defaultLng;
      _mapController?.animateCamera(
        CameraUpdate.newLatLngZoom(LatLng(la, ln), 14),
      );
      return;
    }

    final bottomInset = MediaQuery.sizeOf(context).height * 0.35;
    _animateCameraToBounds(pts, paddingPx: 72 + bottomInset * 0.15);
  }

  Future<void> _initializeMap() async {
    await _addMarkers();
    await _getRoutePolyline();
  }

  Future<void> _addMarkers() async {
    final appState = FFAppState();
    final ride = ridesCache.isNotEmpty ? ridesCache.first : <String, dynamic>{};
    final dropLat = double.tryParse(ride['drop_latitude']?.toString() ?? '') ??
        appState.dropLatitude;
    final dropLng = double.tryParse(ride['drop_longitude']?.toString() ?? '') ??
        appState.dropLongitude;

    final newMarkers = <Marker>{};

    // Drop (red)
    if (dropLat != null && dropLng != null) {
      newMarkers.add(Marker(
        markerId: const MarkerId('drop'),
        position: LatLng(dropLat, dropLng),
        icon: BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueRed),
      ));
    }

    // Driver marker (when accepted/arriving/started)
    if (_rideStatus != STATUS_SEARCHING && ridesCache.isNotEmpty) {
      final ride = ridesCache[0];
      final dLat = double.tryParse(ride['driver_latitude']?.toString() ?? '');
      final dLng = double.tryParse(ride['driver_longitude']?.toString() ?? '');
      if (dLat != null && dLng != null) {
        final driverIcons = await AdminDriverMarkers.load();
        final vtId = getJsonField(ride, r'''$.vehicle_type_id''');
        final vt = vtId is int ? vtId : int.tryParse(vtId?.toString() ?? '');
        final driverIcon = AdminDriverMarkers.forType(driverIcons, vt);
        newMarkers.add(Marker(
          markerId: const MarkerId('driver'),
          position: LatLng(dLat, dLng),
          icon: driverIcon,
        ));
      }
    }

    if (mounted) {
      setState(() {
        // Preserve nearby_ markers (managed by _refreshNearbyDriverMarkers)
        final nearbyMarkers = _markers
            .where((m) => m.markerId.value.startsWith('nearby_'))
            .toSet();
        _markers.clear();
        _markers.addAll(newMarkers);
        if (_rideStatus == STATUS_SEARCHING) {
          _markers.addAll(nearbyMarkers);
        }
      });
    }
  }

  bool get _isPrePickupTracking =>
      _rideStatus == STATUS_ACCEPTED || _rideStatus == STATUS_ARRIVING;

  double _mapFitPaddingPx() {
    if (!mounted) return 100;
    final h = MediaQuery.sizeOf(context).height;
    return 88 + h * 0.12;
  }

  void _stopApproachRouteTimer() {
    _approachRouteTimer?.cancel();
    _approachRouteTimer = null;
  }

  void _startApproachRouteTimer() {
    _stopApproachRouteTimer();
    _approachRouteTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (!mounted || !_isPrePickupTracking) {
        _stopApproachRouteTimer();
        return;
      }
      unawaited(_getRoutePolyline(fitCamera: false));
    });
  }

  void _debouncedLiveRefreshFromDriver() {
    if (!mounted) return;
    if (!_isPrePickupTracking && _rideStatus != STATUS_PICKED_UP) return;
    _routeRefreshDebounce?.cancel();
    _routeRefreshDebounce = Timer(const Duration(milliseconds: 1800), () {
      if (!mounted) return;
      unawaited(_refreshAfterDriverLocation());
    });
  }

  Future<void> _refreshAfterDriverLocation() async {
    await _addMarkers();
    if (_isPrePickupTracking) {
      await _getRoutePolyline(fitCamera: false);
    }
  }

  Future<void> _ensureBookedRoute() async {
    if (ridesCache.isEmpty) return;
    final ride = ridesCache.first;
    final breakdown = ride['fare_breakdown'];
    var encoded = ((breakdown is Map ? breakdown['route_polyline'] : null) ??
        ride['route_polyline'])?.toString();
    if (encoded == null || encoded.isEmpty) {
      final lat = double.tryParse(ride['drop_latitude']?.toString() ?? '');
      final lng = double.tryParse(ride['drop_longitude']?.toString() ?? '');
      if (lat == null || lng == null) return;
      try {
        final response = await PreviewRideLocationRouteCall.call(
          rideId: widget.rideId,
          token: FFAppState().accessToken,
          latitude: lat,
          longitude: lng,
          editPickup: false,
        );
        if (!mounted || !response.succeeded || ridesCache.isEmpty ||
            ridesCache.first['drop_latitude'] != ride['drop_latitude'] ||
            ridesCache.first['drop_longitude'] != ride['drop_longitude'] ||
            ridesCache.first['pickup_latitude'] != ride['pickup_latitude'] ||
            ridesCache.first['pickup_longitude'] != ride['pickup_longitude']) return;
        encoded = getJsonField(response.jsonBody, r'$.data.route_polyline')?.toString();
        if (encoded != null && encoded.isNotEmpty) {
          final current = Map<String, dynamic>.from(ridesCache.first);
          final old = current['fare_breakdown'];
          current['fare_breakdown'] = {
            if (old is Map) ...Map<String, dynamic>.from(old),
            'route_polyline': encoded,
          };
          ridesCache = [current];
        }
      } catch (_) {
        return;
      }
    }
    if (encoded == null || encoded.isEmpty || !mounted) return;
    try {
      final points = _decodePolyline(encoded);
      if (points.length < 2) return;
      setState(() {
        _polylines.removeWhere((line) => line.polylineId.value == 'booked_trip');
        _polylines.add(Polyline(
          polylineId: const PolylineId('booked_trip'),
          points: points,
          color: const Color(0xFFFF7B10),
          width: 5,
        ));
      });
    } catch (_) {
      // Ignore malformed route data.
    }
  }

  /// Fetches directions and updates polyline. [fitCamera] when false avoids fighting user pan/zoom during live updates.
  Future<void> _getRoutePolyline({bool fitCamera = true}) async {
    await _ensureBookedRoute();
    if (!mounted) return;
    if (_rideStatus == STATUS_PICKED_UP) {
      unawaited(_updateRemainingDistance());
    }
    final appState = FFAppState();
    double? fromLat, fromLng, toLat, toLng;
    final bool fullTripRoute =
        _rideStatus == STATUS_SEARCHING || _rideStatus == STATUS_PICKED_UP;

    if (_isPrePickupTracking) {
      if (ridesCache.isNotEmpty) {
        final ride = ridesCache[0];
        fromLat = double.tryParse(ride['driver_latitude']?.toString() ?? '');
        fromLng = double.tryParse(ride['driver_longitude']?.toString() ?? '');
      }
      toLat = (ridesCache.isNotEmpty
              ? double.tryParse(
                  ridesCache.first['pickup_latitude']?.toString() ?? '')
              : null) ??
          appState.pickupLatitude;
      toLng = (ridesCache.isNotEmpty
              ? double.tryParse(
                  ridesCache.first['pickup_longitude']?.toString() ?? '')
              : null) ??
          appState.pickupLongitude;
    } else if (fullTripRoute) {
      final ride =
          ridesCache.isNotEmpty ? ridesCache.first : <String, dynamic>{};
      fromLat = double.tryParse(ride['pickup_latitude']?.toString() ?? '') ??
          appState.pickupLatitude;
      fromLng = double.tryParse(ride['pickup_longitude']?.toString() ?? '') ??
          appState.pickupLongitude;
      toLat = double.tryParse(ride['drop_latitude']?.toString() ?? '') ??
          appState.dropLatitude;
      toLng = double.tryParse(ride['drop_longitude']?.toString() ?? '') ??
          appState.dropLongitude;
    } else {
      return;
    }

    if (fromLat == null || fromLng == null || toLat == null || toLng == null) {
      return;
    }

    if (fullTripRoute && ridesCache.isNotEmpty) {
      final ride = ridesCache.first;
      final fareBreakdown = ride['fare_breakdown'];
      final encodedRoute =
          ((fareBreakdown is Map ? fareBreakdown['route_polyline'] : null) ??
                  ride['route_polyline'])
              ?.toString();
      if (encodedRoute != null && encodedRoute.isNotEmpty) {
        final bookedPoints = _decodePolyline(encodedRoute);
        if (bookedPoints.isNotEmpty) {
          final bookedDistance = double.tryParse(
            ride['ride_distance_km']?.toString() ?? '',
          );
          if (!mounted) return;
          setState(() {
            _polylines
              ..clear()
              ..add(Polyline(
                polylineId: const PolylineId('route'),
                points: bookedPoints,
                color: const Color(0xFFFF7B10),
                width: 5,
                geodesic: true,
              ));
            if (bookedDistance != null && bookedDistance > 0) {
              _totalRoadDistanceKm = bookedDistance;
            }
          });
          if (fitCamera && _mapController != null) {
            await Future.delayed(const Duration(milliseconds: 300));
            if (mounted) {
              _animateCameraToBounds(
                bookedPoints,
                paddingPx: _mapFitPaddingPx(),
              );
            }
          }
          return;
        }
      }
    }

    // The booked trip must use its saved route. Only the separate
    // driver-to-pickup approach may request directions from the device.
    if (fullTripRoute) {
      if (mounted) setState(() => _polylines.clear());
      return;
    }

    try {
      final url = 'https://maps.googleapis.com/maps/api/directions/json?'
          'origin=$fromLat,$fromLng&destination=$toLat,$toLng'
          '&mode=driving'
          '&key=${AppConfig.googleMapsApiKey}';
      final response = await http.get(Uri.parse(url));
      if (response.statusCode != 200) return;

      final json = jsonDecode(response.body) as Map<String, dynamic>;
      if (json['status'] != 'OK' ||
          json['routes'] == null ||
          (json['routes'] as List).isEmpty) {
        return;
      }

      final route = (json['routes'] as List).first as Map<String, dynamic>;
      final poly = route['overview_polyline'];
      if (poly is! Map || poly['points'] == null) return;
      final points = _decodePolyline(poly['points'].toString());

      double? roadDistance;
      String? etaText;
      if (route['legs'] != null && (route['legs'] as List).isNotEmpty) {
        final leg = (route['legs'] as List).first as Map<String, dynamic>;
        final distanceMeters = leg['distance']?['value'] ?? 0;
        roadDistance = (distanceMeters is num) ? distanceMeters / 1000.0 : null;
        etaText = leg['duration']?['text'] as String?;
      }

      if (!mounted) return;

      setState(() {
        _polylines.removeWhere((line) => line.polylineId.value == 'approach');
        _polylines
          ..add(Polyline(
            polylineId: const PolylineId('approach'),
            points: points,
            color: const Color(0xFFFF7B10),
            width: 5,
            geodesic: true,
          ));

        if (_isPrePickupTracking) {
          if (roadDistance != null) _currentRemainingDistance = roadDistance;
          if (etaText != null) _liveEtaText = etaText;
        } else if (_rideStatus == STATUS_PICKED_UP) {
          // Full pickup→drop polyline only; remaining distance comes from driver↔drop (_updateRemainingDistance).
        } else if (_rideStatus == STATUS_SEARCHING) {
          if (roadDistance != null) _currentRemainingDistance = roadDistance;
          if (etaText != null) _liveEtaText = etaText;
        }
      });

      if (fitCamera && _mapController != null && points.isNotEmpty) {
        await Future.delayed(const Duration(milliseconds: 200));
        if (mounted) {
          _animateCameraToBounds(points, paddingPx: _mapFitPaddingPx());
        }
      }
    } catch (e) {
      debugPrint('Route polyline error: $e');
    }
  }

  void _mapInitialStatus(String status) {
    status = status.toLowerCase();
    if (status == 'started' ||
        status == 'in_progress' ||
        status == 'picked_up' ||
        status == 'on_trip' ||
        status == 'qr_scanned' ||
        status == 'ontrip' ||
        status == 'trip_started') {
      _rideStatus = STATUS_PICKED_UP;
    } else if (status == 'arriving' || status == 'arrived') {
      _rideStatus = STATUS_ARRIVING;
    } else if (status == 'accepted' || status == 'driver_assigned') {
      _rideStatus = STATUS_ACCEPTED;
    } else if (_NO_DRIVER_STATUSES.contains(status)) {
      _rideStatus = STATUS_CANCELLED;
      _noDriversAvailable = true;
    }
  }

  void _startSearchTimer() {
    _searchTimer?.cancel();
    _searchTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted || _rideStatus != STATUS_SEARCHING) return;
      final next = _searchSeconds + 1;
      setState(() => _searchSeconds = next);
    });
  }

  bool get _canEditPickupLocation {
    const ok = {
      'searching',
      'accepted',
      'arriving',
      'arrived',
      'driver_assigned',
    };
    return ok.contains(_rideStatus.toLowerCase());
  }

  bool get _canEditDropLocation {
    const ok = {
      'searching',
      'accepted',
      'arriving',
      'arrived',
      'driver_assigned',
      'started',
      'picked_up',
      'in_progress',
      'ontrip',
      'on_trip',
      'qr_scanned',
    };
    return ok.contains(_rideStatus.toLowerCase());
  }

  bool get _showEditLocationAction =>
      (_canEditPickupLocation || _canEditDropLocation) &&
      _rideStatus != STATUS_COMPLETED &&
      _rideStatus != STATUS_CANCELLED;

  void _showEditLocationMenu() {
    final p = _canEditPickupLocation;
    final d = _canEditDropLocation;
    if (p && !d) {
      _openLocationPatchSheet(editPickup: true);
      return;
    }
    if (!p && d) {
      _openLocationPatchSheet(editPickup: false);
      return;
    }
    if (!p && !d) return;
    showModalBottomSheet<void>(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.trip_origin, color: Colors.green),
              title: const Text('Edit pickup'),
              onTap: () {
                Navigator.pop(ctx);
                _openLocationPatchSheet(editPickup: true);
              },
            ),
            ListTile(
              leading: const Icon(Icons.flag, color: Colors.red),
              title: const Text('Edit drop'),
              onTap: () {
                Navigator.pop(ctx);
                _openLocationPatchSheet(editPickup: false);
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openLocationPatchSheet({required bool editPickup}) async {
    if (ridesCache.isEmpty) return;
    final ride = ridesCache.first;
    final lat = editPickup
        ? double.tryParse(ride['pickup_latitude']?.toString() ?? '')
        : double.tryParse(ride['drop_latitude']?.toString() ?? '');
    final lng = editPickup
        ? double.tryParse(ride['pickup_longitude']?.toString() ?? '')
        : double.tryParse(ride['drop_longitude']?.toString() ?? '');
    final address = editPickup
        ? (ride['pickup_location_address'] ?? '').toString()
        : (ride['drop_location_address'] ?? '').toString();

    final result = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => RideLocationPatchSheet(
        rideId: widget.rideId,
        editPickup: editPickup,
        initialLat: lat ?? AppConfig.defaultLat,
        initialLng: lng ?? AppConfig.defaultLng,
        initialAddress: address,
      ),
    );

    if (result == true && mounted) {
      final r = await GetRideDetailsCall.call(
        rideId: widget.rideId,
        token: FFAppState().accessToken,
      );
      if (r.succeeded && mounted) {
        final rideData = getJsonField(r.jsonBody, r'$.data') ?? r.jsonBody;
        if (rideData is Map<String, dynamic>) {
          _processRideUpdate(rideData);
        }
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Route updated. Driver notified.'),
            backgroundColor: Color(0xFF2E7D32),
          ),
        );
      }
    }
  }

  void _startDistanceUpdateTimer() {
    _distanceUpdateTimer?.cancel();
    _distanceUpdateTimer = Timer.periodic(const Duration(seconds: 5), (timer) {
      if (mounted && _rideStatus == STATUS_PICKED_UP) {
        _updateRemainingDistance();
      } else {
        timer.cancel();
      }
    });
  }

  void _stopDistanceUpdateTimer() {
    _distanceUpdateTimer?.cancel();
    _distanceUpdateTimer = null;
  }

  void _startNearbyDriversTimer() {
    _nearbyDriversTimer?.cancel();
    _refreshNearbyDriverMarkers();
    _nearbyDriversTimer = Timer.periodic(const Duration(seconds: 12), (_) {
      if (mounted && _rideStatus == STATUS_SEARCHING) {
        _refreshNearbyDriverMarkers();
      } else {
        _nearbyDriversTimer?.cancel();
      }
    });
  }

  void _stopNearbyDriversTimer() {
    _nearbyDriversTimer?.cancel();
    _nearbyDriversTimer = null;
  }

  Future<void> _refreshNearbyDriverMarkers() async {
    if (!mounted || _rideStatus != STATUS_SEARCHING) return;
    final appState = FFAppState();
    final pickupLat = appState.pickupLatitude;
    final pickupLng = appState.pickupLongitude;
    if (pickupLat == null || pickupLng == null) return;

    try {
      final driverIcons = await AdminDriverMarkers.load();
      final response = await GetNearbyDriversCall.call(
        lat: pickupLat,
        lon: pickupLng,
        radius: 5.0,
        token: appState.accessToken,
      );
      if (!response.succeeded || !mounted || _rideStatus != STATUS_SEARCHING)
        return;

      final allDrivers =
          (getJsonField(response.jsonBody, r'''$.data''') as List?)?.toList() ??
              [];
      final category = appState.selectedRideCategory?.toLowerCase();
      int? targetVt;
      if (category == 'bike')
        targetVt = 2;
      else if (category == 'auto')
        targetVt = 1;
      else if (category == 'car') targetVt = 3;

      final driverMarkers = <Marker>{};
      int idx = 0;

      for (final d in allDrivers) {
        if (getJsonField(d, r'''$.is_active''') != true ||
            getJsonField(d, r'''$.is_online''') != true) continue;
        final dVt = getJsonField(d, r'''$.vehicle_type_id''');
        final driverVt = dVt is int ? dVt : int.tryParse(dVt?.toString() ?? '');
        if (targetVt != null && driverVt != targetVt) continue;
        final lat = getJsonField(d, r'''$.current_location_latitude''');
        final lng = getJsonField(d, r'''$.current_location_longitude''');
        if (lat == null || lng == null) continue;
        final latVal =
            lat is num ? lat.toDouble() : double.tryParse(lat.toString());
        final lngVal =
            lng is num ? lng.toDouble() : double.tryParse(lng.toString());
        if (latVal == null || lngVal == null) continue;
        final driverIcon = AdminDriverMarkers.forType(driverIcons, driverVt);
        driverMarkers.add(Marker(
          markerId: MarkerId('nearby_$idx'),
          position: LatLng(latVal, lngVal),
          icon: driverIcon,
          anchor: const Offset(0.5, 0.5),
          flat: true,
        ));
        idx++;
      }

      if (mounted && _rideStatus == STATUS_SEARCHING) {
        setState(() {
          _markers.removeWhere((m) => m.markerId.value.startsWith('nearby_'));
          _markers.addAll(driverMarkers);
        });
      }
    } catch (e) {
      debugPrint('Error refreshing nearby drivers: $e');
    }
  }

  void _clearNearbyDriverMarkers() {
    if (mounted) {
      setState(() {
        _markers.removeWhere((m) => m.markerId.value.startsWith('nearby_'));
      });
    }
  }

  // ============================================================================
  // API & SOCKET LOGIC
  // ============================================================================

  Future<void> _fetchInitialRideStatus() async {
    print('📡 Fetching initial ride status...');
    try {
      final response = await GetRideDetailsCall.call(
        rideId: widget.rideId,
        token: FFAppState().accessToken,
      );
      if (response.succeeded) {
        final rideData =
            getJsonField(response.jsonBody, r'$.data') ?? response.jsonBody;
        print("✅ Initial Ride Data Fetched");

        // Populate Session Data
        RideSession().rideData = rideData;

        if (mounted) {
          _processRideUpdate(rideData);
        }
      }
    } catch (e) {
      print("❌ Error fetching initial ride status: $e");
    }
  }

  /// Ride phases the rider is waiting on (poll only these).
  bool get _isRideLive =>
      _rideStatus == STATUS_SEARCHING ||
      _rideStatus == STATUS_ACCEPTED ||
      _rideStatus == STATUS_ARRIVING ||
      _rideStatus == STATUS_PICKED_UP;

  /// Every 10 s while the ride is live and the socket is NOT connected, read the ride
  /// over REST so a dropped socket can't freeze the screen (accept / cancel / start /
  /// complete / no-driver are all picked up). Idle while the socket is connected.
  void _startStatusPollFallback() {
    _statusPollTimer?.cancel();
    _statusPollTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      unawaited(_pollRideStatusIfSocketDown());
    });
  }

  Future<void> _pollRideStatusIfSocketDown() async {
    if (!mounted) return;
    if (!_isRideLive) {
      _statusPollTimer?.cancel();
      return;
    }
    if (socket?.connected == true || _statusPollInFlight) return;
    _statusPollInFlight = true;
    try {
      final response = await GetRideDetailsCall.call(
        rideId: widget.rideId,
        token: FFAppState().accessToken,
      );
      if (!mounted || !response.succeeded) return;
      final rideData =
          getJsonField(response.jsonBody, r'$.data') ?? response.jsonBody;
      if (rideData is! Map) return;
      final m = Map<String, dynamic>.from(rideData);
      final raw =
          (m['ride_status'] ?? m['status'])?.toString().toLowerCase().trim();
      // Same status as last processed: nothing to re-run (avoids restarting route
      // timers / map refreshes every 10 s).
      if (raw == null || raw == _lastProcessedRawStatus) return;
      debugPrint('📡 Socket down → REST poll picked up status "$raw"');
      _processRideUpdate(m);
    } catch (e) {
      debugPrint('Ride status poll error: $e');
    } finally {
      _statusPollInFlight = false;
    }
  }

  void _disposeSocket() {
    try {
      socket?.off('ride_updated');
      socket?.off('ride_location_updated');
      socket?.off('live_ride_route');
      socket?.off('no_driver_found');
      socket?.off('ride_expired');
      socket?.off('ride_completed');
      socket?.off('location_update');
      socket?.off('driver_location_update');
      socket?.disconnect();
      socket?.dispose();
    } catch (_) {}
    socket = null;
  }

  void _initializeSocket() {
    final String token = FFAppState().accessToken;
    if (token.isEmpty) {
      print("⚠️ No Access Token for Socket!");
      return;
    }

    try {
      _disposeSocket();
      // 1. Initialize Socket
      socket = IO.io(
        AppConfig.socketUrl,
        IO.OptionBuilder()
            .setPath(AppConfig.socketPath)
            // Keep polling as a fallback for mobile networks/proxies that block
            // WebSocket upgrades, while preserving the TEST API socket path.
            .setTransports(['websocket', 'polling'])
            .disableAutoConnect()
            .enableForceNew()
            .setAuth({'token': token})
            // Keep retrying (was 5 attempts, then the screen froze until reopened).
            .enableReconnection()
            .setReconnectionAttempts(double.infinity)
            .setReconnectionDelay(1000)
            .setReconnectionDelayMax(10000)
            .build(),
      );
      // Read the token on every (re)connect so reconnects after a token refresh
      // don't present the old, expired token.
      socket!.auth = (cb) => cb({'token': FFAppState().accessToken});

      // 2. Setup Listeners
      socket!.onConnect((_) {
        print("✅ Socket CONNECTED: ${socket?.id}");
        // Join the specific ride room
        socket!.emit("watch_entity", {
          "type": "ride",
          "id": widget.rideId,
        });
      });

      socket!
          .onConnectError((data) => print("❌ Socket Connection Error: $data"));
      socket!.onError((data) => print("❌ Socket Error: $data"));
      socket!.onDisconnect((_) => print("⚠️ Socket Disconnected"));

      // 3. Listen for Updates
      socket!.on("ride_updated", (data) {
        print("📡 Socket Event Received");
        if (data != null) {
          _processRideUpdate(data);
        }
      });

      socket!.on('ride_location_updated', (data) {
        if (!mounted || data is! Map) return;
        final m = Map<String, dynamic>.from(data);
        final rid = m['ride_id'] ?? m['rideId'];
        final id = rid is int ? rid : int.tryParse(rid?.toString() ?? '');
        if (id != null && id != widget.rideId) return;
        if (ridesCache.isEmpty) return;
        setState(() {
          final cur = Map<String, dynamic>.from(ridesCache.first);
          if (m['fare_breakdown'] is Map) {
            cur['fare_breakdown'] = m['fare_breakdown'];
            cur.remove('route_polyline');
          }
          if (m['pickup_updated'] == true) {
            if (m['pickup_latitude'] != null) {
              cur['pickup_latitude'] = m['pickup_latitude'];
              FFAppState().pickupLatitude =
                  double.tryParse(m['pickup_latitude'].toString());
            }
            if (m['pickup_longitude'] != null) {
              cur['pickup_longitude'] = m['pickup_longitude'];
              FFAppState().pickupLongitude =
                  double.tryParse(m['pickup_longitude'].toString());
            }
            if (m['pickup_location_address'] != null) {
              cur['pickup_location_address'] = m['pickup_location_address'];
            }
          }
          if (m['drop_updated'] == true) {
            _lastLiveRouteRequest = null;
            _liveRouteCalculatedAt = null;
            _liveRouteExpiresAt = null;
            _currentRemainingDistance = null;
            if (m['drop_latitude'] != null) {
              cur['drop_latitude'] = m['drop_latitude'];
              FFAppState().dropLatitude =
                  double.tryParse(m['drop_latitude'].toString());
            }
            if (m['drop_longitude'] != null) {
              cur['drop_longitude'] = m['drop_longitude'];
              FFAppState().dropLongitude =
                  double.tryParse(m['drop_longitude'].toString());
            }
            if (m['drop_location_address'] != null) {
              cur['drop_location_address'] = m['drop_location_address'];
            }
          }
          if (m['estimated_fare'] != null) {
            cur['estimated_fare'] = m['estimated_fare'];
          }
          if (m['final_fare'] != null) {
            cur['final_fare'] = m['final_fare'];
          }
          if (m['ride_distance_km'] != null) {
            cur['ride_distance_km'] = m['ride_distance_km'];
          }
          ridesCache = [cur];
          RideSession().rideData = cur;
          final ff = m['final_fare'];
          final ef = m['estimated_fare'];
          if (ff != null) {
            _estimatedFare = double.tryParse(ff.toString()) ?? _estimatedFare;
          } else if (ef != null) {
            _estimatedFare = double.tryParse(ef.toString()) ?? _estimatedFare;
          }
        });
        setState(() => _polylines.clear());
        _initializeMap();
        _ensureTotalRoadDistance();
        if (_rideStatus == STATUS_PICKED_UP) {
          _updateRemainingDistance();
        }
      });

      socket!.on('live_ride_route', (data) {
        if (data is! Map || !mounted) return;
        final rideId = int.tryParse(data['ride_id']?.toString() ?? '');
        if (rideId == widget.rideId) _applyLiveRoute(data);
      });

      // Scan-to-Book flow: location_update, ride_completed
      void applyDriverLatLng(Map<String, dynamic> m) {
        final lat = m['lat'] ?? m['latitude'];
        final lng = m['lng'] ?? m['longitude'];
        if (lat != null && lng != null && ridesCache.isNotEmpty) {
          final ride = Map<String, dynamic>.from(ridesCache.first);
          ride['driver_latitude'] =
              lat is num ? lat.toDouble() : double.tryParse(lat.toString());
          ride['driver_longitude'] =
              lng is num ? lng.toDouble() : double.tryParse(lng.toString());
          if (m['eta'] != null) ride['eta'] = m['eta'];
          setState(() => ridesCache = [ride]);
          RideSession().rideData = ride;
          _debouncedLiveRefreshFromDriver();
        }
      }

      socket!.on("location_update", (data) {
        if (data is Map && mounted) {
          applyDriverLatLng(Map<String, dynamic>.from(data));
        }
      });

      socket!.on("driver_location_update", (data) {
        if (data is! Map || !mounted) return;
        final m = Map<String, dynamic>.from(data);
        final driver = m['driver'];
        if (driver is Map) {
          applyDriverLatLng(Map<String, dynamic>.from(driver));
        } else {
          applyDriverLatLng(m);
        }
      });

      socket!.on("ride_completed", (data) {
        if (data != null && mounted) {
          final m = data is Map
              ? Map<String, dynamic>.from(data)
              : <String, dynamic>{};
          m['ride_status'] = 'completed';
          m['status'] = 'completed';
          _processRideUpdate(m);
        }
      });

      // Search closed (timed out / replaced). Old builds ignored this and spun forever.
      socket!.on('ride_expired', (data) {
        if (!mounted || data is! Map) return;
        final m = Map<String, dynamic>.from(data);
        final rid = m['ride_id'] ?? m['rideId'];
        final id = rid is int ? rid : int.tryParse(rid?.toString() ?? '');
        if (id != null && id != widget.rideId) return;
        if (_rideStatus != STATUS_SEARCHING) return; // only ends a search
        final st = (m['ride_status'] ?? 'expired').toString();
        _processRideUpdate({
          'id': widget.rideId,
          'ride_status':
              _NO_DRIVER_STATUSES.contains(st.toLowerCase()) ? st : 'expired',
        });
      });

      // 4. Connect
      socket!.connect();
    } catch (e) {
      print("❌ Socket Initialization Exception: $e");
    }
  }

  void _processRideUpdate(dynamic data) {
    try {
      final updatedRide = Map<String, dynamic>.from(data);
      if (!mounted) return;

      // Update Global Session
      RideSession().rideData = updatedRide;

      final rawStatus = updatedRide['ride_status'] ?? updatedRide['status'];
      final status = rawStatus?.toString().toLowerCase().trim();
      updatedRide['ride_status'] = status;

      print('🔄 Processing Status: "$status"');
      _lastProcessedRawStatus = status;
      final isNoDriverEnd =
          status != null && _NO_DRIVER_STATUSES.contains(status);

      bool navigateToComplete = false;
      String previousStatus = _rideStatus;

      setState(() {
        // 1. Update Cache (Trigger Map Rebuild)
        if (ridesCache.isNotEmpty) {
          ridesCache = [
            {...ridesCache.first, ...updatedRide}
          ];
        } else {
          ridesCache = [updatedRide];
        }

        // 1b. Extract decline count and fare info
        final dc = updatedRide['decline_count'];
        if (dc != null)
          _declineCount = int.tryParse(dc.toString()) ?? _declineCount;
        final tdn = updatedRide['total_drivers_notified'];
        if (tdn != null)
          _totalDriversNotified =
              int.tryParse(tdn.toString()) ?? _totalDriversNotified;
        final ff = updatedRide['final_fare'];
        final ef = updatedRide['estimated_fare'];
        if (ff != null) {
          _estimatedFare = double.tryParse(ff.toString()) ?? _estimatedFare;
        } else if (ef != null) {
          _estimatedFare = double.tryParse(ef.toString()) ?? _estimatedFare;
        }
        final xf = updatedRide['extra_fare'];
        if (xf != null)
          _extraFare = double.tryParse(xf.toString()) ?? _extraFare;

        final bookedDistance = double.tryParse(
          updatedRide['ride_distance_km']?.toString() ?? '',
        );
        if (bookedDistance != null && bookedDistance > 0) {
          _totalRoadDistanceKm = bookedDistance;
        }

        // 2. OTP Extraction (sync to app state for Secure Ride Start UI)
        final incomingOtp = updatedRide['otp'] ??
            updatedRide['ride_otp'] ??
            updatedRide['booking_otp'];
        if (incomingOtp != null) {
          _rideOtp = incomingOtp.toString();
        }

        // 3. Status State Machine
        if (status == 'cancelled' || isNoDriverEnd) {
          _rideStatus = STATUS_CANCELLED;
          _noDriversAvailable = isNoDriverEnd;
          _cancelledByDriver = isNoDriverEnd ? false : !_userInitiatedCancel;
          _statusPollTimer?.cancel();
          _searchTimer?.cancel();
          _rideCheckTimer?.cancel();
          _stopDistanceUpdateTimer();
          _stopNearbyDriversTimer();
          _stopApproachRouteTimer();
          _routeRefreshDebounce?.cancel();
          _markers.removeWhere((m) => m.markerId.value.startsWith('nearby_'));
          socket?.off("ride_updated");
          socket?.off('ride_location_updated');
          socket?.off('no_driver_found');
          socket?.off('ride_expired');
          FFAppState().bookingInProgress = false;
          FFAppState().currentRideId = null;
          RideSession().clear();
        } else if (['accepted', 'driver_assigned'].contains(status)) {
          if (_rideStatus == STATUS_SEARCHING) {
            _rideStatus = STATUS_ACCEPTED;
          }
          _searchTimer?.cancel();
          _stopNearbyDriversTimer();
          _markers.removeWhere((m) => m.markerId.value.startsWith('nearby_'));
          _startApproachRouteTimer();
        } else if (status == 'arriving' || status == 'arrived') {
          // Backend/driver sends 'arrived' when driver reaches pickup; treat same as 'arriving'
          _rideStatus = STATUS_ARRIVING;
          _stopDistanceUpdateTimer();
          _startApproachRouteTimer();
        } else if (status == 'started' ||
            status == 'picked_up' ||
            status == 'in_progress' ||
            status == 'on_trip' ||
            status == 'qr_scanned' ||
            status == 'ontrip' ||
            status == 'trip_started') {
          _stopApproachRouteTimer();
          // ✅ THIS HANDLES DIRECT START
          _rideStatus = STATUS_PICKED_UP;
          _searchTimer
              ?.cancel(); // Stop searching timer if coming from direct start

          if (previousStatus != STATUS_PICKED_UP) {
            _updateRemainingDistance();
            _startDistanceUpdateTimer();
            // PRD: In-trip RideCheck - show "Are you OK?" after 45s
            _rideCheckTimer?.cancel();
            _rideCheckTimer =
                Timer(const Duration(seconds: 45), _showRideCheckDialog);
          }
        } else if (status == 'completed' || status == 'complete') {
          if (_rideStatus != STATUS_COMPLETED) {
            _rideStatus = STATUS_COMPLETED;
            _searchTimer?.cancel();
            _rideCheckTimer?.cancel();
            _stopDistanceUpdateTimer();
            _stopNearbyDriversTimer();
            _stopApproachRouteTimer();
            _routeRefreshDebounce?.cancel();
            navigateToComplete = true;
          }
        }
      });

      // 4. Update Distance Calculation
      if (_rideStatus == STATUS_PICKED_UP) {
        _updateRemainingDistance();
      }

      _ensureTotalRoadDistance();

      // 5. Navigation Handling
      if (navigateToComplete) {
        _handleCompletedRideNavigation(updatedRide);
        return;
      }

      // 6. Fetch Driver Details if missing
      final driverId = updatedRide['driver_id'];
      if (driverId != null &&
          (driverDetails == null || driverDetails!['id'] != driverId) &&
          !isLoadingDriver) {
        _fetchDriverDetails(driverId);
      }

      // 7. Refresh map when status changes
      if (_rideStatus == STATUS_SEARCHING) {
        if (_nearbyDriversTimer == null || !_nearbyDriversTimer!.isActive) {
          _startNearbyDriversTimer();
        }
        _initializeMap();
      } else if (_rideStatus == STATUS_ACCEPTED ||
          _rideStatus == STATUS_ARRIVING ||
          _rideStatus == STATUS_PICKED_UP) {
        _initializeMap();
      }
    } catch (e) {
      print("❌ Error processing ride update: $e");
    }
  }

  Future<void> _updateRemainingDistance() async {
    if (!mounted || _rideStatus != STATUS_PICKED_UP || _liveRouteInFlight)
      return;
    final now = DateTime.now();
    if (_lastLiveRouteRequest != null &&
        now.difference(_lastLiveRouteRequest!) < const Duration(seconds: 10))
      return;
    _lastLiveRouteRequest = now;
    _liveRouteInFlight = true;
    try {
      final response = await RiderLiveRouteCall.call(
        rideId: widget.rideId,
        token: FFAppState().accessToken,
      );
      if (!mounted || _rideStatus != STATUS_PICKED_UP) return;
      final data = getJsonField(response.jsonBody, r'$.data');
      if (response.succeeded && data is Map) {
        _applyLiveRoute(data);
      } else {
        _clearExpiredLiveRoute();
      }
    } catch (e) {
      debugPrint('Live route unavailable: $e');
      _clearExpiredLiveRoute();
    } finally {
      _liveRouteInFlight = false;
    }
  }

  void _clearExpiredLiveRoute() {
    if (!mounted || _rideStatus != STATUS_PICKED_UP) return;
    if (_liveRouteExpiresAt == null ||
        !_liveRouteExpiresAt!.isAfter(DateTime.now())) {
      setState(() => _currentRemainingDistance = null);
    }
  }

  void _applyLiveRoute(Map<dynamic, dynamic> data) {
    if (!mounted || _rideStatus != STATUS_PICKED_UP) return;
    final calculated =
        DateTime.tryParse(data['calculated_at']?.toString() ?? '');
    final expires = DateTime.tryParse(data['expires_at']?.toString() ?? '');
    final distance = double.tryParse(data['distance_km']?.toString() ?? '');
    if (calculated == null ||
        expires == null ||
        !expires.isAfter(DateTime.now()) ||
        distance == null ||
        distance < 0 ||
        (distance == 0 && data['route_source'] != 'google_navigation_sdk') ||
        (_liveRouteCalculatedAt != null &&
            !calculated.isAfter(_liveRouteCalculatedAt!))) return;
    if (ridesCache.isNotEmpty) {
      final ride = ridesCache.first;
      final lat = double.tryParse(ride['drop_latitude']?.toString() ?? '');
      final lng = double.tryParse(ride['drop_longitude']?.toString() ?? '');
      final routeLat =
          double.tryParse(data['destination_latitude']?.toString() ?? '');
      final routeLng =
          double.tryParse(data['destination_longitude']?.toString() ?? '');
      if (lat != null &&
          lng != null &&
          routeLat != null &&
          routeLng != null &&
          ((lat - routeLat).abs() > 0.000001 ||
              (lng - routeLng).abs() > 0.000001)) return;
    }
    final encoded = data['route_polyline']?.toString();
    final points = encoded == null ? <LatLng>[] : _decodePolyline(encoded);
    final duration = data['duration_min'];
    setState(() {
      _liveRouteCalculatedAt = calculated;
      _liveRouteExpiresAt = expires;
      _currentRemainingDistance = distance;
      if (duration != null) _liveEtaText = '$duration min';
      if (points.isNotEmpty) {
        _polylines
          ..clear()
          ..add(Polyline(
            polylineId: const PolylineId('route'),
            points: points,
            color: const Color(0xFFFF7B10),
            width: 5,
            geodesic: true,
          ));
      }
    });
  }

  // ... (Keep existing Navigation & Fetch Driver logic) ...
  Future<void> _handleCompletedRideNavigation(
      Map<String, dynamic> rideData) async {
    if (_completionSheetShown) return;
    _completionSheetShown = true;
    _stopDistanceUpdateTimer();
    socket?.off("ride_updated");
    socket?.off('ride_location_updated');
    socket?.off('no_driver_found');

    RideSession().rideData = rideData;
    FFAppState().currentRideId = widget.rideId;

    // Ensure we have driver data before navigating
    if (driverDetails != null) {
      RideSession().driverData = driverDetails;
    } else if (rideData['driver'] != null) {
      final nestedDriver = rideData['driver'];
      RideSession().driverData = nestedDriver is Map<String, dynamic>
          ? nestedDriver
          : Map<String, dynamic>.from(nestedDriver);
    } else if (rideData['driver_id'] != null) {
      await _fetchDriverDetailsSync(rideData['driver_id']);
    }

    // ✅ REFRESH WALLET BALANCE IF WALLET PAYMENT WAS USED
    final paymentMethod =
        rideData['payment_method'] ?? rideData['payment_type'];
    if (paymentMethod != null &&
        paymentMethod.toString().toLowerCase() == 'wallet') {
      print(
          '💳 Ride completed with Wallet payment, refreshing wallet balance...');
      try {
        final appState = FFAppState();
        final walletRes = await GetwalletCall.call(
          userId: appState.userid,
          token: appState.accessToken,
        );

        if (walletRes.succeeded) {
          final balanceStr = GetwalletCall.walletBalance(walletRes.jsonBody);
          final double balance = double.tryParse(balanceStr ?? '0') ?? 0.0;
          appState.walletBalance = balance;
          print('✅ Wallet balance refreshed: ₹${balance.toStringAsFixed(2)}');
        }
      } catch (e) {
        print('⚠️ Error refreshing wallet: $e');
        // Don't fail the navigation if wallet refresh fails
      }
    }

    if (!mounted) return;

    final rawFare = rideData['estimated_fare'] ?? rideData['fare'];
    final fareAmount = rawFare is num
        ? rawFare
        : num.tryParse(
            rawFare?.toString().replaceAll(RegExp(r'[^\d.]'), '') ?? '');
    final paymentMethodForSheet =
        (rideData['payment_method'] ?? rideData['payment_type'] ?? 'cash')
            .toString();

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      isDismissible: false,
      enableDrag: false,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (sheetContext) => SafeArea(
        top: false,
        child: SizedBox(
          height: MediaQuery.sizeOf(sheetContext).height * 0.9,
          child: Column(
            children: [
              const SizedBox(height: 14),
              Container(
                width: 42,
                height: 4,
                decoration: BoxDecoration(
                  color: const Color(0xFFDDDDDD),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              Expanded(
                child: RidecompletWidget(
                  rideId: widget.rideId,
                  userId: FFAppState().userid,
                  paymentMethod: paymentMethodForSheet,
                  fareAmount: fareAmount,
                  pickupLocation: rideData['pickup_location_address'] ??
                      rideData['pickup_address']?.toString(),
                  dropoffLocation: rideData['drop_location_address'] ??
                      rideData['drop_address']?.toString(),
                  distance: rideData['ride_distance_km']?.toString() ??
                      rideData['distance']?.toString(),
                  duration: rideData['duration']?.toString(),
                  fare: rawFare == null ? null : '₹$rawFare',
                  driverDetails: RideSession().driverData,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _fetchDriverDetailsSync(dynamic driverId) async {
    try {
      final response = await GetDriverDetailsCall.call(
        driverId: driverId,
        token: FFAppState().accessToken,
      );
      if (response.succeeded && mounted) {
        RideSession().driverData = response.jsonBody;
      }
    } catch (e) {
      print('Sync driver fetch failed: $e');
    }
  }

  Future<void> _fetchDriverDetails(dynamic driverId) async {
    if (!mounted) return;
    setState(() => isLoadingDriver = true);
    try {
      final response = await GetDriverDetailsCall.call(
        driverId: driverId,
        token: FFAppState().accessToken,
      );
      if (response.succeeded && mounted) {
        setState(() {
          driverDetails = response.jsonBody;
          isLoadingDriver = false;
          RideSession().driverData = driverDetails;

          // If we are searching/accepted, and we found a driver, imply arriving
          if (_rideStatus == STATUS_SEARCHING) {
            _rideStatus = STATUS_ACCEPTED;
          }
        });
      } else {
        if (mounted) setState(() => isLoadingDriver = false);
      }
    } catch (e) {
      if (mounted) setState(() => isLoadingDriver = false);
    }
  }

  Future<void> _cancelRide(String reason) async {
    if (_isCancelling) return;
    setState(() {
      _isCancelling = true;
      _userInitiatedCancel = true;
    });
    try {
      final response = await CancelRide.call(
        rideId: widget.rideId,
        cancellationReason: reason,
        token: FFAppState().accessToken,
        cancelledBy: 'user',
      );
      if (mounted) {
        if (response.succeeded) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: Text(FFLocalizations.of(context)
                  .getText('ride_cancelled_success')),
              backgroundColor: Colors.green));
          setState(() {
            _rideStatus = STATUS_CANCELLED;
            _searchTimer?.cancel();
            _stopDistanceUpdateTimer();
            _stopApproachRouteTimer();
            _routeRefreshDebounce?.cancel();
          });
          FFAppState().bookingInProgress = false;
          FFAppState().currentRideId = null;
          RideSession().clear();
          Future.delayed(const Duration(seconds: 2), () {
            if (mounted) context.pop();
          });
        } else {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: Text(
                  FFLocalizations.of(context).getText('ride_cancel_failed')),
              backgroundColor: Colors.red));
        }
      }
    } finally {
      if (mounted) setState(() => _isCancelling = false);
    }
  }

  Future<void> _handleRebook() async {
    if (_isRebooking) return;
    setState(() => _isRebooking = true);

    try {
      final response = await RebookRideCall.call(
        rideId: widget.rideId,
        token: FFAppState().accessToken,
      );

      if (response.succeeded) {
        final newRideId = RebookRideCall.newRideId(response.jsonBody);
        final newFare = RebookRideCall.estimatedFare(response.jsonBody);
        final newExtra =
            RebookRideCall.extraFareResponse(response.jsonBody) ?? 0.0;

        if (mounted && newRideId != null && newRideId != widget.rideId) {
          FFAppState().currentRideId = newRideId;
          FFAppState().bookingInProgress = true;
          context.pushReplacementNamed(
            RideRequestScreen.routeName,
            queryParameters: {
              'rideId': '$newRideId',
              if (_totalRoadDistanceKm != null)
                'totalDistanceKm': _totalRoadDistanceKm!.toString(),
              if (_liveEtaText != null && _liveEtaText!.trim().isNotEmpty)
                'totalDuration': _liveEtaText!,
            },
          );
          return;
        }

        if (!mounted) return;
        setState(() {
          _rideStatus = STATUS_SEARCHING;
          _cancelledByDriver = false;
          _noDriversAvailable = false;
          _userInitiatedCancel = false;
          _isRebooking = false;
          _searchSeconds = 0;
          _noDriverNudgeMessage = null;
          _serverSuggestedExtra = null;
          if (newFare != null) _estimatedFare = newFare;
          _extraFare = newExtra;
        });

        _startSearchTimer();
        _startNearbyDriversTimer();
        _initializeSocket();
        _startStatusPollFallback();
        _initializeMap();

        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Rebooking successful! Searching for drivers...'),
              backgroundColor: Colors.green,
            ),
          );
        }
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
                'Rebooking failed: ${RebookRideCall.message(response.jsonBody) ?? "Unknown error"}'),
            backgroundColor: Colors.red,
          ),
        );
        setState(() => _isRebooking = false);
      }
    } catch (e) {
      print('❌ Error during rebooking: $e');
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('An error occurred during rebooking.'),
          backgroundColor: Colors.red,
        ),
      );
      setState(() => _isRebooking = false);
    }
  }

  Future<void> _handleRebookWithExtra(int extraAmount) async {
    if (_isRebooking) return;
    setState(() => _isRebooking = true);

    try {
      final response = await RebookRideCall.call(
        rideId: widget.rideId,
        token: FFAppState().accessToken,
        extraFare: extraAmount,
      );

      if (response.succeeded) {
        final newRideId = RebookRideCall.newRideId(response.jsonBody);
        final newFare =
            RebookRideCall.estimatedFare(response.jsonBody) ?? _estimatedFare;
        final newExtra = RebookRideCall.extraFareResponse(response.jsonBody) ??
            extraAmount.toDouble();

        if (mounted && newRideId != null && newRideId != widget.rideId) {
          FFAppState().currentRideId = newRideId;
          FFAppState().bookingInProgress = true;
          context.pushReplacementNamed(
            RideRequestScreen.routeName,
            queryParameters: {
              'rideId': '$newRideId',
              if (_totalRoadDistanceKm != null)
                'totalDistanceKm': _totalRoadDistanceKm!.toString(),
              if (_liveEtaText != null && _liveEtaText!.trim().isNotEmpty)
                'totalDuration': _liveEtaText!,
            },
          );
          return;
        }

        if (!mounted) return;
        setState(() {
          _rideStatus = STATUS_SEARCHING;
          _cancelledByDriver = false;
          _userInitiatedCancel = false;
          _isRebooking = false;
          _searchSeconds = 0;
          _declineCount = 0;
          _totalDriversNotified = 0;
          _estimatedFare = newFare;
          _extraFare = newExtra;
          _noDriverNudgeMessage = null;
          _serverSuggestedExtra = null;
        });

        _startSearchTimer();
        _startNearbyDriversTimer();
        _initializeSocket();
        _initializeMap();

        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Searching with + ₹$extraAmount extra!'),
            backgroundColor: Colors.green,
          ),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
                'Rebook failed: ${RebookRideCall.message(response.jsonBody) ?? "Unknown error"}'),
            backgroundColor: Colors.red,
          ),
        );
        setState(() => _isRebooking = false);
      }
    } catch (e) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('An error occurred during rebooking.'),
          backgroundColor: Colors.red,
        ),
      );
      setState(() => _isRebooking = false);
    }
  }

  Future<void> _makeCall(String? phoneNumber) async {
    final raw = (phoneNumber ?? '').trim();
    if (raw.isEmpty || raw == 'null') return;
    String clean = raw.replaceAll(RegExp(r'[^\d+]'), '');
    if (!clean.startsWith('+') && RegExp(r'^\d{10}$').hasMatch(clean))
      clean = '+91$clean';
    try {
      await launchUrl(Uri(scheme: 'tel', path: clean),
          mode: LaunchMode.externalApplication);
    } catch (_) {}
  }

  void _showCancelDialog() {
    showDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: Text(
              FFLocalizations.of(context).getText('ride_cancel_dialog_title'),
              style: GoogleFonts.inter(fontWeight: FontWeight.w700)),
          content: Text(
              FFLocalizations.of(context).getText('ride_cancel_dialog_text')),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text(FFLocalizations.of(context).getText('no'))),
            TextButton(
              onPressed: () {
                Navigator.pop(context);
                _cancelRide('Customer requested cancellation');
              },
              child: Text(FFLocalizations.of(context).getText('yes_cancel'),
                  style: const TextStyle(color: Colors.red)),
            ),
          ],
        );
      },
    );
  }

  Future<bool> _onBackPressed() async {
    if (_rideStatus == STATUS_CANCELLED || _rideStatus == STATUS_COMPLETED)
      return true;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(
            FFLocalizations.of(context).getText('ride_back_restriction'))));
    return false;
  }

  @override
  void dispose() {
    _searchTimer?.cancel();
    _statusPollTimer?.cancel();
    _rideCheckTimer?.cancel();
    _stopDistanceUpdateTimer();
    _stopNearbyDriversTimer();
    _stopApproachRouteTimer();
    _routeRefreshDebounce?.cancel();
    _disposeSocket();
    _model.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // canPop: false prevents the user from leaving unless you manually trigger it
      // canPop: true allows the back button to work naturally
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        // If the system already handled the pop, do nothing
        if (didPop) {
          return;
        }

        // Call your existing _onBackPressed function
        final shouldPop = await _onBackPressed();

        // If your logic says "yes, let's leave", trigger the pop manually
        if (shouldPop && context.mounted) {
          context.pop();
        }
      },
      child: Scaffold(
        key: scaffoldKey,
        backgroundColor: Colors.white,
        body: Stack(
          children: [
            // Map (Full Screen)
            Positioned.fill(
              child: GoogleMap(
                style: googleMapStyleStrings[GoogleMapStyle.uber],
                onMapCreated: (c) {
                  _mapController = c;
                  _initializeMap();
                },
                initialCameraPosition: CameraPosition(
                  target: LatLng(
                    FFAppState().pickupLatitude ?? AppConfig.defaultLat,
                    FFAppState().pickupLongitude ?? AppConfig.defaultLng,
                  ),
                  zoom: 14,
                ),
                markers: _markers,
                polylines: _polylines,
                zoomControlsEnabled: false,
                myLocationEnabled: true,
                myLocationButtonEnabled: false,
                mapType: MapType.normal,
                padding: EdgeInsets.only(
                  bottom: _rideStatus == STATUS_SEARCHING
                      ? MediaQuery.of(context).size.height * 0.11
                      : MediaQuery.of(context).size.height * 0.4,
                ),
              ),
            ),

            // Map refresh / recenter button (similar to driver app)
            Positioned(
              top: MediaQuery.of(context).padding.top + 80,
              right: 16,
              child: Material(
                color: Colors.white,
                elevation: 6.0,
                shadowColor: Colors.black26,
                shape: const CircleBorder(),
                child: IconButton(
                  tooltip: 'Current location',
                  onPressed: () async {
                    try {
                      final controller = _mapController;
                      if (controller == null) return;
                      final position = await Geolocator.getCurrentPosition();
                      final zoom = await controller.getZoomLevel();
                      if (!mounted) return;
                      await controller.animateCamera(CameraUpdate.newLatLngZoom(
                        LatLng(position.latitude, position.longitude),
                        zoom < 16 ? 16 : zoom,
                      ));
                    } catch (e) {
                      debugPrint('Error refreshing map: $e');
                    }
                  },
                  icon: const Icon(
                    Icons.my_location_rounded,
                    color: Color(0xFFFF7B10),
                  ),
                ),
              ),
            ),

            // Header (Stays on top)
            Positioned(top: 0, left: 0, right: 0, child: _buildHeader()),

            // 3. Draggable Bottom Sheet (Driver Details / Search)
            DraggableScrollableSheet(
              initialChildSize: _rideStatus == STATUS_SEARCHING
                  ? 0.88
                  : (_rideStatus == STATUS_CANCELLED ? 0.45 : 0.45),
              minChildSize: _rideStatus == STATUS_SEARCHING
                  ? 0.38
                  : (_rideStatus == STATUS_CANCELLED ? 0.45 : 0.25),
              maxChildSize: _rideStatus == STATUS_SEARCHING
                  ? 0.96
                  : (_rideStatus == STATUS_CANCELLED ? 0.45 : 0.90),
              builder: (context, scrollController) {
                return Container(
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius:
                        const BorderRadius.vertical(top: Radius.circular(28)),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.12),
                        blurRadius: 24,
                        offset: const Offset(0, -6),
                      ),
                    ],
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: _buildBottomComponent(scrollController),
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  static const String _supportNumber = '+919100088718';
  static const String _emergencyNumber = '112';

  Future<bool> _callEmergencySosApi() async {
    final userId = FFAppState().userid;
    if (userId == 0 || widget.rideId <= 0) return false;
    double lat = 0, lng = 0;
    try {
      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(timeLimit: Duration(seconds: 8)),
      );
      lat = pos.latitude;
      lng = pos.longitude;
    } catch (_) {
      try {
        final pos = await Geolocator.getLastKnownPosition();
        if (pos == null) return false;
        lat = pos.latitude;
        lng = pos.longitude;
      } catch (_) {
        return false;
      }
    }
    try {
      final response = await EmergencySosCall.call(
        rideId: widget.rideId,
        userId: userId,
        latitude: lat,
        longitude: lng,
        token: FFAppState().accessToken,
      );
      return response.succeeded &&
          EmergencySosCall.success(response.jsonBody) == true;
    } catch (e) {
      debugPrint('EmergencySos API error: $e');
      return false;
    }
  }

  Future<void> _reportSosAndCallSupport() async {
    final report = _callEmergencySosApi();
    final call = Uri(scheme: 'tel', path: _supportNumber);
    try {
      final opened = await launchUrl(call, mode: LaunchMode.externalApplication);
      if (!opened && mounted) {
        scaffoldKey.currentState?.showBottomSheet(
          (_) => const SafeArea(child: Text('Unable to open the phone app. Call 112 for an emergency.')),
        );
      }
    } catch (_) {
      // Reporting the incident must still proceed if the dialer is unavailable.
    }
    final sent = await report;
    if (!sent && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('SOS could not be sent. Call 112 if you need emergency assistance.'),
        duration: Duration(seconds: 8),
      ));
    }
  }

  Future<void> _createSupportTicketForIncident(
      String title, String source) async {
    final userId = FFAppState().userid;
    if (userId == 0) return;
    final rideId = widget.rideId;
    final desc = 'User triggered $source during active ride. Ride ID: $rideId.';
    await CreateSupportTicketCall.call(
      ticketType: 'ride_issue',
      ticketTitle: title,
      ticketDescription: desc,
      userId: userId,
      priorityLevel: 'high',
      token: FFAppState().accessToken,
    );
  }

  void _showRideCheckDialog() {
    if (!mounted || _rideCheckShown) return;
    _rideCheckShown = true;
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Row(
          children: [
            Icon(Icons.check_circle_outline, color: primaryColor, size: 28),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                  FFLocalizations.of(context).getText('ride_check_title'),
                  style: GoogleFonts.inter(fontWeight: FontWeight.w700)),
            ),
          ],
        ),
        content: Text(
          FFLocalizations.of(context).getText('ride_check_text'),
          style: GoogleFonts.inter(fontSize: 15),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              Navigator.pop(ctx);
              _callEmergencySosApi();
              _createSupportTicketForIncident(
                  'RideCheck - I need help', 'RideCheck');
              launchUrl(Uri(scheme: 'tel', path: _supportNumber),
                  mode: LaunchMode.externalApplication);
            },
            child: Text(FFLocalizations.of(context).getText('ride_check_help'),
                style: GoogleFonts.inter(
                    color: Colors.red, fontWeight: FontWeight.w600)),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            style: FilledButton.styleFrom(backgroundColor: primaryColor),
            child: Text(FFLocalizations.of(context).getText('ride_check_fine'),
                style: GoogleFonts.inter(color: Colors.white)),
          ),
        ],
      ),
    );
  }

  void _handleShareTrip() {
    final ride = ridesCache.isNotEmpty ? ridesCache[0] : null;
    final pickup =
        ride?['pickup_location_address'] ?? FFAppState().pickuplocation;
    final drop = ride?['drop_location_address'] ?? FFAppState().droplocation;
    final rideId = ride?['id'] ?? widget.rideId;
    final eta = _currentRemainingDistance != null
        ? '~${(_currentRemainingDistance! / 0.5).round() * 2} mins'
        : 'En route';
    final shareText =
        'My UGO ride: $pickup → $drop. Ride ID: $rideId. ETA: $eta. Track: https://ugotaxiservices.com';
    showModalBottomSheet(
      context: context,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(FFLocalizations.of(context).getText('ride_share_trip'),
                  style: GoogleFonts.inter(
                      fontSize: 18, fontWeight: FontWeight.w700)),
              const SizedBox(height: 16),
              ListTile(
                leading: Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                      color: const Color(0xFF25D366).withValues(alpha: 0.2),
                      shape: BoxShape.circle),
                  child: const Icon(Icons.chat,
                      color: Color(0xFF25D366), size: 24),
                ),
                title: Text('WhatsApp',
                    style: GoogleFonts.inter(fontWeight: FontWeight.w600)),
                onTap: () {
                  Navigator.pop(ctx);
                  launchUrl(
                      Uri.parse(
                          'https://wa.me/?text=${Uri.encodeComponent(shareText)}'),
                      mode: LaunchMode.externalApplication);
                },
              ),
              ListTile(
                leading: Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                      color: Colors.blue.withValues(alpha: 0.2),
                      shape: BoxShape.circle),
                  child: Icon(Icons.sms, color: Colors.blue[700], size: 24),
                ),
                title: Text('SMS',
                    style: GoogleFonts.inter(fontWeight: FontWeight.w600)),
                onTap: () {
                  Navigator.pop(ctx);
                  launchUrl(
                      Uri(scheme: 'sms', queryParameters: {'body': shareText}),
                      mode: LaunchMode.externalApplication);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _handleSosPressed() {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Row(
          children: [
            Icon(Icons.emergency, color: Colors.red[700], size: 28),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                FFLocalizations.of(context).getText('sos_title'),
                style: GoogleFonts.inter(fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              FFLocalizations.of(context).getText('sos_text'),
              style: GoogleFonts.inter(fontSize: 14, height: 1.4),
            ),
            const SizedBox(height: 16),
            TextButton.icon(
              onPressed: () {
                Navigator.pop(context);
                launchUrl(Uri(scheme: 'tel', path: _emergencyNumber),
                    mode: LaunchMode.externalApplication);
              },
              icon: Icon(Icons.emergency, size: 16, color: Colors.red),
              label: Text(FFLocalizations.of(context).getText('sos_call_112'),
                  style: GoogleFonts.inter(
                      color: Colors.red, fontWeight: FontWeight.w600)),
            ),
          ],
        ),
        contentPadding: const EdgeInsets.fromLTRB(24, 16, 24, 0),
        actionsAlignment: MainAxisAlignment.end,
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(FFLocalizations.of(context).getText('no'),
                style: GoogleFonts.inter(
                    color: FlutterFlowTheme.of(context).secondaryText)),
          ),
          FilledButton.icon(
            onPressed: () async {
              Navigator.pop(context);
              await _reportSosAndCallSupport();
            },
            icon: Icon(Icons.phone, size: 18, color: Colors.white),
            label:
                Text(FFLocalizations.of(context).getText('sos_call_support')),
            style: FilledButton.styleFrom(
              backgroundColor: primaryColor,
              foregroundColor: Colors.white,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHeader() {
    return Container(
      padding: EdgeInsets.only(
        top: MediaQuery.of(context).padding.top + 12,
        left: 16,
        right: 16,
        bottom: 16,
      ),
      decoration: BoxDecoration(
        color: FlutterFlowTheme.of(context).secondaryBackground,
        boxShadow: [
          BoxShadow(
              color: Colors.black.withValues(alpha: 0.05),
              blurRadius: 8,
              offset: const Offset(0, 2))
        ],
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              _rideStatus == STATUS_SEARCHING
                  ? FFLocalizations.of(context).getText('finding_ride')
                  : FFLocalizations.of(context).getText('your_ride'),
              style:
                  GoogleFonts.inter(fontSize: 18, fontWeight: FontWeight.w700),
            ),
          ),
          if (_showEditLocationAction)
            IconButton(
              onPressed: _showEditLocationMenu,
              icon: const Icon(Icons.edit_location_alt_outlined),
              color: primaryColor,
              tooltip: 'Edit pickup or drop',
            ),
          if (_rideStatus != STATUS_SEARCHING) ...[
            GestureDetector(
              onTap: _handleSosPressed,
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color:
                      FlutterFlowTheme.of(context).error.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(
                      color: FlutterFlowTheme.of(context)
                          .error
                          .withValues(alpha: 0.4),
                      width: 1),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.emergency, size: 18, color: Colors.red[700]),
                    const SizedBox(width: 6),
                    Text(
                      FFLocalizations.of(context).getText('sos'),
                      style: GoogleFonts.inter(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: FlutterFlowTheme.of(context).error,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                  color: FlutterFlowTheme.of(context).primaryBackground,
                  borderRadius: BorderRadius.circular(20)),
              child: Row(
                children: [
                  const Icon(Icons.shield_outlined,
                      size: 16, color: primaryColor),
                  const SizedBox(width: 4),
                  Text(FFLocalizations.of(context).getText('safety'),
                      style: GoogleFonts.inter(
                          fontSize: 13, fontWeight: FontWeight.w600)),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  String _driverDisplayName() {
    final d = driverDetails;
    if (d == null) return 'Driver';
    final f = d['first_name']?.toString() ?? '';
    final l = d['last_name']?.toString() ?? '';
    final n = '$f $l'.trim();
    return n.isNotEmpty ? n : 'Driver';
  }

  void _openRideChat() {
    final ride = ridesCache.isNotEmpty ? ridesCache[0] : null;
    final id = ride?['id'] ?? widget.rideId;
    if (!context.mounted) return;
    context.pushNamed(
      RideChatWidget.routeName,
      queryParameters: {
        'rideId': id.toString(),
        'partnerName': _driverDisplayName(),
      },
    );
  }

  bool get _isChatAvailableForStatus {
    final s = _rideStatus.toLowerCase();
    return s == STATUS_ACCEPTED ||
        s == STATUS_ARRIVING ||
        s == STATUS_PICKED_UP;
  }

  void _showTripDetails() {
    final ride = ridesCache.isNotEmpty ? ridesCache.first : null;
    final app = FFAppState();
    String field(List<String> keys, String fallback) {
      for (final key in keys) {
        final value = ride?[key]?.toString().trim();
        if (value != null && value.isNotEmpty) return value;
      }
      return fallback;
    }

    final pickup = field(
        ['pickup_location_address', 'pickup_address'], app.pickuplocation);
    final drop =
        field(['drop_location_address', 'drop_address'], app.droplocation);
    final fare = field(['final_fare', 'estimated_fare'],
        _estimatedFare > 0 ? _estimatedFare.toStringAsFixed(0) : '');
    final distance = _totalRoadDistanceKm;
    final payment = field(['payment_method', 'payment_type'], '');
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Expanded(
                    child: Text('Trip Details',
                        style: TextStyle(
                            fontSize: 20, fontWeight: FontWeight.w700)),
                  ),
                  IconButton(
                    onPressed: () => Navigator.pop(ctx),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.trip_origin, color: Colors.green),
                title: const Text('Pickup'),
                subtitle: Text(pickup.isEmpty ? 'Not available yet' : pickup),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.location_on, color: Colors.red),
                title: const Text('Drop'),
                subtitle: Text(drop.isEmpty ? 'Not available yet' : drop),
              ),
              if (fare.isNotEmpty)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Fare'),
                  trailing: Text('₹$fare'),
                ),
              if (distance != null && distance > 0)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Distance'),
                  trailing: Text('${distance.toStringAsFixed(1)} km'),
                ),
              if (payment.isNotEmpty)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Payment'),
                  trailing: Text(payment),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBottomComponent(ScrollController scrollController) {
    if (_rideStatus == STATUS_SEARCHING) {
      final bottomInset = MediaQuery.paddingOf(context).bottom;
      return CustomScrollView(
        controller: scrollController,
        physics: const AlwaysScrollableScrollPhysics(
          parent: BouncingScrollPhysics(),
        ),
        slivers: [
          SliverToBoxAdapter(
            child: SearchingRideComponent(
              searchSeconds: _searchSeconds,
              onCancel: _showCancelDialog,
              onTripDetails: _showTripDetails,
              declineCount: _declineCount,
              totalDriversNotified: _totalDriversNotified,
              estimatedFare: _estimatedFare,
              extraFare: _extraFare,
            ),
          ),
          SliverToBoxAdapter(child: SizedBox(height: 12 + bottomInset)),
        ],
      );
    } else if (_rideStatus == STATUS_CANCELLED) {
      return SingleChildScrollView(
        controller: scrollController,
        child: RideCancelledComponent(
          onBackToHome: () {
            FFAppState().bookingInProgress = false;
            FFAppState().currentRideId = null;
            FFAppState().currentRideOtp = '';
            if (context.mounted) context.goNamed(HomeWidget.routeName);
          },
          onFindNewRide: _cancelledByDriver
              ? () {
                  FFAppState().bookingInProgress = false;
                  FFAppState().currentRideId = null;
                  FFAppState().currentRideOtp = '';
                  if (context.mounted) context.pop();
                }
              : null,
          onRebook: (_cancelledByDriver || _noDriversAvailable)
              ? _handleRebook
              : null,
          rebookingFee: 20,
          cancelledByDriver: _cancelledByDriver,
          title: _noDriversAvailable ? 'No drivers available right now' : null,
          subtitle: _noDriversAvailable
              ? 'All nearby captains are busy. Please try again in a moment.'
              : null,
          rebookLabel: _noDriversAvailable ? 'Try Again' : null,
        ),
      );
    } else {
      return DriverDetailsComponent(
        onTripDetails: _showTripDetails,
        isLoading: isLoadingDriver,
        driverDetails: driverDetails,
        driverId: ridesCache.isNotEmpty ? ridesCache[0]['driver_id'] : null,
        rideOtp: _rideOtp,
        ridesCache: ridesCache,
        onCall: _makeCall,
        onCancel: _showCancelDialog,
        onShare: _handleShareTrip,
        onChat: _isChatAvailableForStatus ? _openRideChat : null,
        rideStatus: _rideStatus,
        currentRemainingDistance: _currentRemainingDistance,
        liveEtaText: _liveEtaText,
        totalRoadDistanceKm: _totalRoadDistanceKm,
        scrollController: scrollController,
      );
    }
  }
}
