import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:maplibre_gl/maplibre_gl.dart';

/// Track Maps navigation prototype. Search/routing currently use public
/// demonstration endpoints; replace them with Track-hosted services before
/// production rollout.
class TrackMapsPrototypePage extends StatefulWidget {
  const TrackMapsPrototypePage({super.key});

  @override
  State<TrackMapsPrototypePage> createState() => _TrackMapsPrototypePageState();
}

class _TrackMapsPrototypePageState extends State<TrackMapsPrototypePage> {
  static const LatLng baghdad = LatLng(33.3152, 44.3661);
  static const String demoStyle =
      'https://tiles.openfreemap.org/styles/liberty';

  final TextEditingController _search = TextEditingController();
  final FlutterTts _tts = FlutterTts();
  MapLibreMapController? _map;
  StreamSubscription<Position>? _gps;
  Timer? _searchDebounce;
  Position? _position;
  List<Map<String, dynamic>> _suggestions = [];
  List<LatLng> _routePoints = [];
  Map<String, dynamic>? _destination;
  Line? _routeLine;
  Circle? _destinationCircle;
  Symbol? _driverSymbol;
  bool _styleLoaded = false;
  bool _searching = false;
  bool _routing = false;
  bool _following = true;
  bool _navigating = false;
  String? _error;
  double? _distanceMeters;
  double? _durationSeconds;
  DateTime? _arrivalTime;

  @override
  void initState() {
    super.initState();
    _tts.setLanguage('ar');
    _tts.setSpeechRate(.48);
    _startGps();
  }

  Future<void> _startGps() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) {
        throw Exception('فعّل خدمة الموقع GPS أولاً.');
      }
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        throw Exception('اسمح للتطبيق بالوصول إلى الموقع لاستخدام الملاحة.');
      }
      final first = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.bestForNavigation,
        ),
      );
      if (!mounted) return;
      setState(() {
        _position = first;
        _error = null;
      });
      _gps?.cancel();
      _gps = Geolocator.getPositionStream(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.bestForNavigation,
          distanceFilter: 2,
        ),
      ).listen(_onPosition, onError: (Object e) {
        if (mounted) setState(() => _error = 'تعذر تحديث GPS: $e');
      });
      _map?.animateCamera(
        CameraUpdate.newLatLngZoom(
          LatLng(first.latitude, first.longitude),
          16,
        ),
      );
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  Future<void> _onPosition(Position p) async {
    if (!mounted) return;
    setState(() => _position = p);
    final point = LatLng(p.latitude, p.longitude);
    await _updateDriverSymbol(point, p.heading);
    if (_following && _map != null) {
      await _map!.animateCamera(
        CameraUpdate.newCameraPosition(
          CameraPosition(
            target: point,
            zoom: 16,
            bearing: p.heading.isFinite && p.heading >= 0 ? p.heading : 0,
            tilt: 35,
          ),
        ),
        duration: const Duration(milliseconds: 450),
      );
    }
    if (_navigating && _destination != null && _routePoints.isNotEmpty) {
      _checkOffRoute(p);
    }
  }

  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    if (value.trim().length < 2) {
      setState(() => _suggestions = []);
      return;
    }
    _searchDebounce = Timer(const Duration(milliseconds: 450), () {
      _fetchSuggestions(value.trim());
    });
  }

  Future<List<Map<String, dynamic>>> _searchPhoton(String query) async {
    final uri = Uri.https('photon.komoot.io', '/api/', {
      'q': query,
      'lang': 'ar',
      'limit': '8',
      'lat': (_position?.latitude ?? baghdad.latitude).toString(),
      'lon': (_position?.longitude ?? baghdad.longitude).toString(),
    });
    final response = await http.get(uri).timeout(const Duration(seconds: 8));
    if (response.statusCode != 200) {
      throw Exception('Photon HTTP ${response.statusCode}');
    }
    final data = jsonDecode(response.body) as Map<String, dynamic>;
    return List<Map<String, dynamic>>.from(data['features'] ?? []);
  }

  Future<List<Map<String, dynamic>>> _searchOpenStreetMap(String query) async {
    // Fallback geocoder. Keep requests user-triggered and throttled by the
    // search debounce; respect the public Nominatim usage policy.
    final uri = Uri.https('nominatim.openstreetmap.org', '/search', {
      'q': query,
      'format': 'jsonv2',
      'addressdetails': '1',
      'limit': '8',
      'countrycodes': 'iq',
      'accept-language': 'ar',
    });
    final response = await http.get(uri, headers: {
      'User-Agent': 'TrackBiker/1.3.3 (Iraq navigation app)',
      'Accept': 'application/json',
    }).timeout(const Duration(seconds: 12));
    if (response.statusCode != 200) {
      throw Exception('OpenStreetMap search HTTP ${response.statusCode}');
    }
    final rows = List<Map<String, dynamic>>.from(jsonDecode(response.body) as List);
    return rows.map((row) {
      final address = Map<String, dynamic>.from(row['address'] ?? {});
      final name = (row['name'] ?? row['display_name'] ?? '').toString();
      final city = (address['city'] ?? address['town'] ?? address['suburb'] ??
          address['county'] ?? '').toString();
      final district = (address['neighbourhood'] ?? address['quarter'] ??
          address['residential'] ?? '').toString();
      return <String, dynamic>{
        'type': 'Feature',
        'geometry': {
          'type': 'Point',
          'coordinates': [
            double.tryParse(row['lon']?.toString() ?? '') ?? 0,
            double.tryParse(row['lat']?.toString() ?? '') ?? 0,
          ],
        },
        'properties': {
          'name': name,
          'district': district,
          'city': city,
          'country': 'العراق',
        },
      };
    }).where((feature) {
      final coordinates = feature['geometry']['coordinates'] as List;
      return coordinates[0] != 0 && coordinates[1] != 0;
    }).toList();
  }

  Future<void> _fetchSuggestions(String query) async {
    if (query.trim().length < 2) return;
    setState(() {
      _searching = true;
      _error = null;
      _suggestions = [];
    });
    try {
      List<Map<String, dynamic>> features;
      try {
        features = await _searchPhoton(query);
      } catch (_) {
        // Photon may refuse connections in some networks. Fall back to
        // OpenStreetMap's Nominatim search instead of exposing a socket error.
        features = await _searchOpenStreetMap(query);
      }
      if (!mounted) return;
      setState(() => _suggestions = features);
      if (features.isEmpty) {
        setState(() => _error = 'لم نعثر على نتائج داخل العراق. جرّب اسم الحي أو الشارع بصياغة أخرى.');
      }
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'خدمة البحث غير متاحة حالياً. تحقق من الإنترنت وحاول مرة أخرى.');
      }
    } finally {
      if (mounted) setState(() => _searching = false);
    }
  }

  String _placeName(Map<String, dynamic> properties) {
    final parts = <String>[];
    for (final key in ['name', 'district', 'locality', 'city', 'state']) {
      final value = properties[key]?.toString().trim();
      if (value != null && value.isNotEmpty && !parts.contains(value)) {
        parts.add(value);
      }
    }
    return parts.isEmpty ? 'مكان بدون اسم واضح' : parts.join('، ');
  }

  Future<void> _chooseDestination(Map<String, dynamic> feature) async {
    final geometry = Map<String, dynamic>.from(feature['geometry'] ?? {});
    final coordinates = List<num>.from(geometry['coordinates'] ?? []);
    if (coordinates.length < 2) return;
    final properties = Map<String, dynamic>.from(feature['properties'] ?? {});
    final point = LatLng(
      coordinates[1].toDouble(),
      coordinates[0].toDouble(),
    );
    setState(() {
      _destination = {'name': _placeName(properties), 'point': point};
      _search.text = _placeName(properties);
      _suggestions = [];
      _error = null;
    });
    await _buildRoute();
  }

  Future<void> _buildRoute({bool announce = true}) async {
    final p = _position;
    final destination = _destination;
    if (p == null || destination == null) {
      setState(() => _error = 'بانتظار تحديد موقع GPS.');
      return;
    }
    setState(() {
      _routing = true;
      _error = null;
    });
    try {
      final end = destination['point'] as LatLng;
      final coords = '${p.longitude},${p.latitude};${end.longitude},${end.latitude}';
      final uri = Uri.https(
        'router.project-osrm.org',
        '/route/v1/driving/$coords',
        {'overview': 'full', 'geometries': 'geojson', 'steps': 'true'},
      );
      final response = await http.get(uri).timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) {
        throw Exception('خدمة حساب المسار غير متاحة حالياً.');
      }
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final routes = List<Map<String, dynamic>>.from(data['routes'] ?? []);
      if (routes.isEmpty) throw Exception('لم يُعثر على مسار قيادة لهذه الوجهة.');
      final selected = routes.first;
      final geometry = Map<String, dynamic>.from(selected['geometry'] ?? {});
      final coordinates = List<List<dynamic>>.from(geometry['coordinates'] ?? []);
      final points = coordinates
          .map((c) => LatLng((c[1] as num).toDouble(), (c[0] as num).toDouble()))
          .toList();
      final distance = (selected['distance'] as num).toDouble();
      final duration = (selected['duration'] as num).toDouble();
      if (!mounted) return;
      setState(() {
        _routePoints = points;
        _distanceMeters = distance;
        _durationSeconds = duration;
        _arrivalTime = DateTime.now().add(Duration(seconds: duration.round()));
        _navigating = true;
      });
      await _drawRoute(end);
      if (announce) {
        await _tts.speak(
          'تم إعداد المسار إلى ${destination['name']}. المسافة ${(distance / 1000).toStringAsFixed(1)} كيلومتر، والوقت المتوقع ${(duration / 60).round()} دقيقة.',
        );
      }
    } catch (e) {
      if (mounted) setState(() => _error = 'تعذر إعداد المسار: $e');
    } finally {
      if (mounted) setState(() => _routing = false);
    }
  }

  Future<void> _updateDriverSymbol(LatLng point, double heading) async {
    final map = _map;
    if (map == null || !_styleLoaded) return;
    final rotation = heading.isFinite && heading >= 0 ? heading : 0.0;
    final options = SymbolOptions(
      geometry: point,
      textField: '▲',
      textSize: 30,
      textColor: '#0879df',
      textHaloColor: '#ffffff',
      textHaloWidth: 2,
      textRotate: rotation,
    );
    if (_driverSymbol == null) {
      _driverSymbol = await map.addSymbol(options);
    } else {
      await map.updateSymbol(_driverSymbol!, options);
    }
  }

  Future<void> _drawRoute(LatLng destination) async {
    final map = _map;
    if (map == null || !_styleLoaded) return;
    if (_routeLine != null) {
      await map.removeLine(_routeLine!);
      _routeLine = null;
    }
    if (_destinationCircle != null) {
      await map.removeCircle(_destinationCircle!);
      _destinationCircle = null;
    }
    if (_routePoints.length > 1) {
      _routeLine = await map.addLine(LineOptions(
        geometry: _routePoints,
        lineColor: '#0879df',
        lineWidth: 6,
        lineOpacity: .92,
        lineJoin: 'round',
      ));
    }
    _destinationCircle = await map.addCircle(CircleOptions(
      geometry: destination,
      circleRadius: 9,
      circleColor: '#e53935',
      circleStrokeColor: '#ffffff',
      circleStrokeWidth: 3,
    ));
    if (_routePoints.isNotEmpty) {
      await map.animateCamera(
        CameraUpdate.newLatLngBounds(
          _boundsFor(_routePoints),
          left: 48,
          top: 160,
          right: 48,
          bottom: 220,
        ),
        duration: const Duration(milliseconds: 700),
      );
    }
  }

  LatLngBounds _boundsFor(List<LatLng> points) {
    var south = points.first.latitude;
    var north = south;
    var west = points.first.longitude;
    var east = west;
    for (final point in points.skip(1)) {
      south = math.min(south, point.latitude);
      north = math.max(north, point.latitude);
      west = math.min(west, point.longitude);
      east = math.max(east, point.longitude);
    }
    return LatLngBounds(southwest: LatLng(south, west), northeast: LatLng(north, east));
  }

  void _checkOffRoute(Position p) {
    if (_routePoints.isEmpty || _routing) return;
    var nearest = double.infinity;
    for (final point in _routePoints) {
      nearest = math.min(
        nearest,
        Geolocator.distanceBetween(p.latitude, p.longitude, point.latitude, point.longitude),
      );
    }
    if (nearest > 90) {
      _buildRoute(announce: false);
    }
  }

  Future<void> _stopNavigation() async {
    await _tts.stop();
    final map = _map;
    if (map != null) {
      if (_routeLine != null) await map.removeLine(_routeLine!);
      if (_destinationCircle != null) await map.removeCircle(_destinationCircle!);
    }
    if (!mounted) return;
    setState(() {
      _routeLine = null;
      _destinationCircle = null;
      _routePoints = [];
      _destination = null;
      _distanceMeters = null;
      _durationSeconds = null;
      _arrivalTime = null;
      _navigating = false;
      _search.clear();
    });
  }

  String _formatArrival(DateTime? value) {
    if (value == null) return '—';
    final local = value.toLocal();
    final hour = local.hour % 12 == 0 ? 12 : local.hour % 12;
    final minute = local.minute.toString().padLeft(2, '0');
    return '${hour.toString().padLeft(2, '0')}:$minute ${local.hour >= 12 ? 'مساءً' : 'صباحاً'}';
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _gps?.cancel();
    _search.dispose();
    _tts.stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final speed = _position == null ? null : (_position!.speed * 3.6).clamp(0, 300);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Track Maps - الملاحة'),
        backgroundColor: const Color(0xff082d63),
        foregroundColor: Colors.white,
        actions: [
          IconButton(
            tooltip: _following ? 'إيقاف تتبع الخريطة' : 'اتباع موقعي',
            onPressed: () {
              setState(() => _following = !_following);
              if (_following && _position != null) {
                _map?.animateCamera(CameraUpdate.newLatLngZoom(
                  LatLng(_position!.latitude, _position!.longitude), 16,
                ));
              }
            },
            icon: Icon(_following ? Icons.gps_fixed : Icons.gps_not_fixed),
          ),
        ],
      ),
      body: Stack(
        children: [
          MapLibreMap(
            initialCameraPosition: const CameraPosition(target: baghdad, zoom: 12),
            styleString: demoStyle,
            onMapCreated: (controller) {
              _map = controller;
              if (_position != null) {
                controller.animateCamera(CameraUpdate.newLatLngZoom(
                  LatLng(_position!.latitude, _position!.longitude), 16,
                ));
              }
            },
            onStyleLoadedCallback: () async {
              if (!mounted) return;
              setState(() => _styleLoaded = true);
              if (_position != null) {
                await _updateDriverSymbol(
                  LatLng(_position!.latitude, _position!.longitude),
                  _position!.heading,
                );
              }
              if (_destination != null) {
                await _drawRoute(_destination!['point'] as LatLng);
              }
            },
            compassEnabled: true,
            rotateGesturesEnabled: true,
            tiltGesturesEnabled: true,
            zoomGesturesEnabled: true,
            scrollGesturesEnabled: true,
          ),
          Positioned(
            left: 12,
            right: 12,
            top: 12,
            child: Column(
              children: [
                Material(
                  elevation: 5,
                  borderRadius: BorderRadius.circular(16),
                  child: TextField(
                    controller: _search,
                    onChanged: _onSearchChanged,
                    onSubmitted: _fetchSuggestions,
                    textInputAction: TextInputAction.search,
                    decoration: InputDecoration(
                      hintText: 'ابحث عن منطقة أو شارع في بغداد والعراق',
                      prefixIcon: const Icon(Icons.search, color: Color(0xff0879df)),
                      suffixIcon: _searching
                          ? const Padding(
                              padding: EdgeInsets.all(14),
                              child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                            )
                          : IconButton(
                              onPressed: _search.text.trim().isEmpty ? null : () => _fetchSuggestions(_search.text.trim()),
                              icon: const Icon(Icons.arrow_forward_rounded),
                            ),
                      filled: true,
                      fillColor: Colors.white,
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide.none),
                    ),
                  ),
                ),
                if (_suggestions.isNotEmpty)
                  Container(
                    margin: const EdgeInsets.only(top: 6),
                    constraints: const BoxConstraints(maxHeight: 260),
                    decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(14), boxShadow: const [BoxShadow(color: Color(0x22000000), blurRadius: 8)]),
                    child: ListView.separated(
                      shrinkWrap: true,
                      padding: EdgeInsets.zero,
                      itemCount: _suggestions.length,
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (context, index) {
                        final feature = _suggestions[index];
                        final props = Map<String, dynamic>.from(feature['properties'] ?? {});
                        return ListTile(
                          dense: true,
                          leading: const Icon(Icons.location_on_outlined, color: Color(0xff0879df)),
                          title: Text(_placeName(props), maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: Text((props['country'] ?? 'العراق').toString(), maxLines: 1),
                          onTap: () => _chooseDestination(feature),
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),
          if (_error != null)
            Positioned(
              left: 12,
              right: 12,
              top: 82,
              child: Material(
                color: Colors.white,
                borderRadius: BorderRadius.circular(12),
                elevation: 3,
                child: Padding(
                  padding: const EdgeInsets.all(10),
                  child: Text(_error!, style: const TextStyle(color: Colors.red, fontSize: 12)),
                ),
              ),
            ),
          Positioned(
            right: 12,
            bottom: _navigating ? 166 : 22,
            child: FloatingActionButton.small(
              heroTag: 'track-maps-follow',
              onPressed: () {
                setState(() => _following = true);
                if (_position != null) {
                  _map?.animateCamera(CameraUpdate.newLatLngZoom(
                    LatLng(_position!.latitude, _position!.longitude), 16,
                  ));
                }
              },
              child: const Icon(Icons.my_location_rounded),
            ),
          ),
          if (_navigating)
            Positioned(
              left: 12,
              right: 12,
              bottom: 12,
              child: Card(
                elevation: 8,
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.flag_rounded, color: Colors.red),
                          const SizedBox(width: 8),
                          Expanded(child: Text(_destination?['name']?.toString() ?? 'الوجهة', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w900))),
                          IconButton(onPressed: _stopNavigation, tooltip: 'إنهاء الملاحة', icon: const Icon(Icons.close)),
                        ],
                      ),
                      Row(
                        children: [
                          Expanded(child: _metric('المسافة', _distanceMeters == null ? '—' : '${(_distanceMeters! / 1000).toStringAsFixed(1)} كم', Icons.route)),
                          Expanded(child: _metric('الوقت المتبقي', _durationSeconds == null ? '—' : '${(_durationSeconds! / 60).ceil()} دقيقة', Icons.schedule)),
                          Expanded(child: _metric('الوصول المتوقع', _formatArrival(_arrivalTime), Icons.flag)),
                        ],
                      ),
                      const Divider(),
                      Row(
                        children: [
                          Expanded(child: Text('السرعة الحالية: ${speed == null ? '—' : speed.toStringAsFixed(0)} كم/س', style: const TextStyle(fontWeight: FontWeight.w800))),
                          Text(speed == null ? 'بانتظار GPS' : speed < 2.5 ? 'متوقف' : speed < 12 ? 'بطيء' : 'متحرك', style: const TextStyle(color: Color(0xff0879df), fontWeight: FontWeight.w800)),
                        ],
                      ),
                      if (_routing) const LinearProgressIndicator(),
                    ],
                  ),
                ),
              ),
            ),
          Positioned(
            left: 12,
            bottom: _navigating ? 190 : 22,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
              decoration: BoxDecoration(color: Colors.white.withOpacity(.94), borderRadius: BorderRadius.circular(8)),
              child: const Text('© OpenStreetMap contributors', style: TextStyle(fontSize: 10, color: Colors.black87)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _metric(String label, String value, IconData icon) {
    return Column(
      children: [
        Icon(icon, color: const Color(0xff0879df), size: 19),
        const SizedBox(height: 4),
        Text(value, textAlign: TextAlign.center, style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 13)),
        Text(label, textAlign: TextAlign.center, style: const TextStyle(fontSize: 10, color: Colors.black54)),
      ],
    );
  }
}


/// Shared Track Maps renderer for the manager's live fleet view.
/// It reuses the exact MapLibre style used by the navigation prototype, but
/// consumes server/socket locations rather than starting a device GPS stream.
class TrackMapLiveDriver {
  final String id;
  final String name;
  final double latitude;
  final double longitude;
  final String status;
  final double speedKmh;
  final Color color;

  const TrackMapLiveDriver({
    required this.id,
    required this.name,
    required this.latitude,
    required this.longitude,
    required this.status,
    required this.speedKmh,
    required this.color,
  });
}

class TrackMapsLiveMap extends StatefulWidget {
  final List<TrackMapLiveDriver> drivers;
  final double? restaurantLatitude;
  final double? restaurantLongitude;

  const TrackMapsLiveMap({
    super.key,
    required this.drivers,
    this.restaurantLatitude,
    this.restaurantLongitude,
  });

  @override
  State<TrackMapsLiveMap> createState() => _TrackMapsLiveMapState();
}

class _TrackMapsLiveMapState extends State<TrackMapsLiveMap> {
  static const LatLng _baghdad = LatLng(33.3152, 44.3661);
  static const String _style =
      'https://tiles.openfreemap.org/styles/liberty';

  MapLibreMapController? _map;
  final Map<String, Symbol> _driverSymbols = {};
  Symbol? _restaurantSymbol;
  bool _styleLoaded = false;
  bool _hasFitted = false;
  String _fitSignature = '';

  @override
  void didUpdateWidget(covariant TrackMapsLiveMap oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_styleLoaded) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncLiveMarkers();
      });
    }
  }

  String _hex(Color color) =>
      '#${color.value.toRadixString(16).substring(2).toUpperCase()}';

  List<LatLng> get _knownPoints => [
        for (final driver in widget.drivers)
          LatLng(driver.latitude, driver.longitude),
        if (widget.restaurantLatitude != null &&
            widget.restaurantLongitude != null)
          LatLng(widget.restaurantLatitude!, widget.restaurantLongitude!),
      ];

  String get _currentFitSignature {
    final ids = widget.drivers.map((driver) => driver.id).toList()..sort();
    return [
      ...ids,
      'restaurant:${widget.restaurantLatitude},${widget.restaurantLongitude}',
    ].join('|');
  }

  Future<void> _syncLiveMarkers() async {
    final map = _map;
    if (map == null || !_styleLoaded || !mounted) return;

    final activeIds = widget.drivers.map((driver) => driver.id).toSet();
    final removedIds = _driverSymbols.keys
        .where((id) => !activeIds.contains(id))
        .toList();
    for (final id in removedIds) {
      final symbol = _driverSymbols.remove(id);
      if (symbol != null) {
        try {
          await map.removeSymbol(symbol);
        } catch (_) {}
      }
    }

    for (final driver in widget.drivers) {
      final color = _hex(driver.color);
      final speed = driver.speedKmh.isFinite
          ? '${driver.speedKmh.toStringAsFixed(0)} كم/س'
          : 'السرعة غير متاحة';
      final options = SymbolOptions(
        geometry: LatLng(driver.latitude, driver.longitude),
        textField: '● ${driver.name}\n${driver.status} • $speed',
        textSize: 12,
        textColor: color,
        textHaloColor: '#FFFFFF',
        textHaloWidth: 2,
        textAnchor: 'bottom',
      );
      final existing = _driverSymbols[driver.id];
      try {
        if (existing == null) {
          _driverSymbols[driver.id] = await map.addSymbol(options);
        } else {
          await map.updateSymbol(existing, options);
        }
      } catch (_) {
        _driverSymbols.remove(driver.id);
        try {
          _driverSymbols[driver.id] = await map.addSymbol(options);
        } catch (_) {}
      }
    }

    if (widget.restaurantLatitude != null &&
        widget.restaurantLongitude != null) {
      final options = SymbolOptions(
        geometry: LatLng(
          widget.restaurantLatitude!,
          widget.restaurantLongitude!,
        ),
        textField: '★ المطعم',
        textSize: 15,
        textColor: '#1769C2',
        textHaloColor: '#FFFFFF',
        textHaloWidth: 2.5,
        textAnchor: 'bottom',
      );
      try {
        if (_restaurantSymbol == null) {
          _restaurantSymbol = await map.addSymbol(options);
        } else {
          await map.updateSymbol(_restaurantSymbol!, options);
        }
      } catch (_) {
        _restaurantSymbol = null;
        try {
          _restaurantSymbol = await map.addSymbol(options);
        } catch (_) {}
      }
    } else if (_restaurantSymbol != null) {
      try {
        await map.removeSymbol(_restaurantSymbol!);
      } catch (_) {}
      _restaurantSymbol = null;
    }

    final signature = _currentFitSignature;
    if (!_hasFitted || signature != _fitSignature) {
      _fitSignature = signature;
      _hasFitted = true;
      _fitKnownLocations();
    }
  }

  Future<void> _fitKnownLocations() async {
    final map = _map;
    final points = _knownPoints;
    if (map == null || points.isEmpty) return;
    if (points.length == 1) {
      await map.animateCamera(
        CameraUpdate.newLatLngZoom(points.first, 16),
        duration: const Duration(milliseconds: 650),
      );
      return;
    }
    var south = points.first.latitude;
    var north = south;
    var west = points.first.longitude;
    var east = west;
    for (final point in points.skip(1)) {
      south = math.min(south, point.latitude);
      north = math.max(north, point.latitude);
      west = math.min(west, point.longitude);
      east = math.max(east, point.longitude);
    }
    await map.animateCamera(
      CameraUpdate.newLatLngBounds(
        LatLngBounds(
          southwest: LatLng(south, west),
          northeast: LatLng(north, east),
        ),
        left: 56,
        top: 56,
        right: 56,
        bottom: 56,
      ),
      duration: const Duration(milliseconds: 650),
    );
  }

  @override
  Widget build(BuildContext context) {
    final fallback = widget.restaurantLatitude != null &&
            widget.restaurantLongitude != null
        ? LatLng(widget.restaurantLatitude!, widget.restaurantLongitude!)
        : _baghdad;
    return Stack(
      children: [
        MapLibreMap(
          initialCameraPosition: CameraPosition(
            target: _knownPoints.isNotEmpty ? _knownPoints.first : fallback,
            zoom: 14,
          ),
          styleString: _style,
          onMapCreated: (controller) {
            _map = controller;
          },
          onStyleLoadedCallback: () {
            if (!mounted) return;
            setState(() => _styleLoaded = true);
            _syncLiveMarkers();
          },
          compassEnabled: true,
          rotateGesturesEnabled: true,
          tiltGesturesEnabled: true,
          zoomGesturesEnabled: true,
          scrollGesturesEnabled: true,
        ),
        Positioned(
          right: 12,
          bottom: 12,
          child: FloatingActionButton.small(
            heroTag: 'track-maps-live-fit',
            tooltip: 'عرض المطعم والسائقين',
            onPressed: _fitKnownLocations,
            child: const Icon(Icons.center_focus_strong_rounded),
          ),
        ),
        Positioned(
          left: 12,
          bottom: 12,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: Colors.white.withOpacity(.94),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              'مباشر • ${widget.drivers.length} سائق على الخريطة',
              style: const TextStyle(
                color: Color(0xff173b2f),
                fontSize: 11,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
        ),
        if (!_styleLoaded)
          const Center(child: CircularProgressIndicator()),
        if (_styleLoaded && widget.drivers.isEmpty &&
            (widget.restaurantLatitude == null ||
                widget.restaurantLongitude == null))
          const Positioned(
            top: 12,
            left: 12,
            right: 12,
            child: Card(
              child: Padding(
                padding: EdgeInsets.all(10),
                child: Text(
                  'بانتظار وصول مواقع السائقين أو حفظ موقع المطعم.',
                  textAlign: TextAlign.center,
                ),
              ),
            ),
          ),
      ],
    );
  }
}
