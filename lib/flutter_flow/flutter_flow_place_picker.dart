import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import '/services/hyderabad_places_client.dart';

import '/core/app_config.dart';
import 'flutter_flow_widgets.dart';
import 'lat_lng.dart' as ll;
import 'place.dart';

/// The booking area polygon shared with the rider map and search API.
bool isHyderabadPlace(double lat, double lng) {
  const boundary = <List<double>>[
    [17.59, 78.29], [17.60, 78.52], [17.54, 78.67], [17.37, 78.73],
    [17.23, 78.56], [17.19, 78.42], [17.30, 78.23], [17.46, 78.20],
  ];
  if (!lat.isFinite || !lng.isFinite) return false;
  var inside = false;
  for (var i = 0, j = boundary.length - 1; i < boundary.length; j = i++) {
    final a = boundary[i], b = boundary[j];
    if ((a[0] > lat) != (b[0] > lat) &&
        lng < (b[1] - a[1]) * (lat - a[0]) / (b[0] - a[0]) + a[1]) {
      inside = !inside;
    }
  }
  return inside;
}

class FlutterFlowPlacePicker extends StatefulWidget {
  const FlutterFlowPlacePicker({
    super.key,
    required this.iOSGoogleMapsApiKey,
    required this.androidGoogleMapsApiKey,
    required this.webGoogleMapsApiKey,
    required this.defaultText,
    this.icon,
    required this.buttonOptions,
    required this.onSelect,
    this.proxyBaseUrl,
    this.onPlaceDetailsBusy,
  });

  final String iOSGoogleMapsApiKey, androidGoogleMapsApiKey, webGoogleMapsApiKey;
  final String? defaultText, proxyBaseUrl;
  final Widget? icon;
  final FFButtonOptions buttonOptions;
  final Function(FFPlace place) onSelect;
  final ValueChanged<bool>? onPlaceDetailsBusy;

  @override
  State<FlutterFlowPlacePicker> createState() => _FlutterFlowPlacePickerState();
}

class _FlutterFlowPlacePickerState extends State<FlutterFlowPlacePicker> {
  String? _selectedPlace;
  @override
  Widget build(BuildContext context) => FFButtonWidget(
    text: _selectedPlace ?? widget.defaultText ?? 'Search places',
    icon: widget.icon,
    options: widget.buttonOptions,
    onPressed: () async {
      final place = await showDialog<FFPlace>(
        context: context,
        builder: (_) => const _HyderabadSearchDialog(),
      );
      if (place != null && mounted) {
        setState(() => _selectedPlace = place.name);
        widget.onSelect(place);
      }
    },
  );
}

class _HyderabadSearchDialog extends StatefulWidget {
  const _HyderabadSearchDialog();
  @override
  State<_HyderabadSearchDialog> createState() => _HyderabadSearchDialogState();
}

class _HyderabadSearchDialogState extends State<_HyderabadSearchDialog> {
  Timer? _debounce;
  int _revision = 0;
  bool _loading = false, _unavailable = false;
  String _query = '';
  List<FFPlace> _places = [];
  Future<List<dynamic>>? _local;

  @override
  void dispose() {
    _debounce?.cancel();
    super.dispose();
  }

  double? _number(dynamic v) => v is num ? v.toDouble() : double.tryParse('$v');
  String _key(String s) => s.toLowerCase().trim().replaceAll(RegExp(r'\s+'), ' ');

  FFPlace? _place(dynamic row, {bool local = false}) {
    if (row is! Map) return null;
    final lat = _number(row['lat']), lng = _number(row['lng']);
    if (lat == null || lng == null || !isHyderabadPlace(lat, lng)) return null;
    final name = (row[local ? 'n' : 'main_text'] ?? '').toString().trim();
    if (name.isEmpty) return null;
    final address = local ? '$name, Hyderabad' : (row['description'] ?? name).toString();
    return FFPlace(latLng: ll.LatLng(lat, lng), name: name, address: address,
      city: 'Hyderabad', state: 'Telangana', country: 'India');
  }

  void _changed(String value) {
    _debounce?.cancel();
    final revision = ++_revision;
    final query = value.trim();
    setState(() {
      _query = query;
      _places = [];
      _loading = query.isNotEmpty;
      _unavailable = false;
    });
    if (query.isEmpty) return;
    _debounce = Timer(const Duration(milliseconds: 300), () => _search(query, revision));
  }

  Future<void> _search(String query, int revision) async {
    bool current() => mounted && revision == _revision;
    final matches = <FFPlace>[];
    final seen = <String>{};
    try {
      _local ??= rootBundle.loadString('assets/jsons/hyderabad_places.json')
        .then((s) => (jsonDecode(s)['places'] as List));
      final rows = await _local!;
      final q = _key(query);
      for (final row in rows) {
        if (row is! Map) continue;
        final names = [row['n'], ...((row['a'] as List?) ?? [])];
        if (!names.any((n) => _key(n.toString()).split(' ').any((w) => w.startsWith(q)) ||
            _key(n.toString()).startsWith(q))) continue;
        final place = _place(row, local: true);
        if (place != null && seen.add(_key(place.name))) matches.add(place);
        if (matches.length >= 12) break;
      }
    } catch (_) {}
    if (!current()) return;
    setState(() => _places = List.of(matches));
    var failed = false;
    try {
      final uri = Uri.parse('${AppConfig.baseApiUrl}/api/service-areas/hyderabad/places')
        .replace(queryParameters: {'input': query});
      final response = await HyderabadPlacesClient.get(uri, isCurrent: current);
      if (response == null || !current()) return;
      if (response.statusCode != 200) throw StateError('Search unavailable');
      final rows = jsonDecode(response.body)['data']?['predictions'] as List? ?? [];
      for (final row in rows) {
        final place = _place(row);
        if (place != null && seen.add(_key(place.name))) matches.add(place);
      }
    } catch (_) {
      failed = true;
    }
    if (!current()) return;
    setState(() {
      _places = matches.take(20).toList();
      _loading = false;
      _unavailable = failed && matches.isEmpty;
    });
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: TextField(
      autofocus: true,
      decoration: const InputDecoration(hintText: 'Search Hyderabad', prefixIcon: Icon(Icons.search)),
      onChanged: _changed,
    ),
    content: SizedBox(
      width: double.maxFinite,
      height: 300,
      child: _places.isEmpty
        ? Center(child: _loading ? const CircularProgressIndicator() :
            Text(_query.isEmpty ? 'Search within Hyderabad' :
              _unavailable ? 'Search unavailable. Try again.' : 'No matching Hyderabad locations'))
        : ListView.builder(
            itemCount: _places.length,
            itemBuilder: (context, index) {
              final place = _places[index];
              return ListTile(
                leading: const Icon(Icons.place_outlined),
                title: Text(place.name),
                subtitle: Text(place.address, maxLines: 2, overflow: TextOverflow.ellipsis),
                onTap: () => Navigator.of(context).pop(place),
              );
            },
          ),
    ),
    actions: [TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close'))],
  );
}
