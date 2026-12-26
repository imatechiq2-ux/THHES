import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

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
                    style: const TextStyle(color: Color(0xff172633), fontWeight: FontWeight.w600),
                    onChanged: _onSearchChanged,
                    onSubmitted: _fetchSuggestions,
                    textInputAction: TextInputAction.search,
                    decoration: InputDecoration(
                      hintText: 'ابحث عن منطقة أو شارع في بغداد والعراق',
                      hintStyle: const TextStyle(color: Color(0xff596873), fontWeight: FontWeight.w500),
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
            bottom: _navigating ? 270 : 22,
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
                color: const Color(0xff172633),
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
                          Expanded(child: Text(_destination?['name']?.toString() ?? 'الوجهة', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w900, color: Colors.white))),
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
                          Expanded(child: Text('السرعة الحالية: ${speed == null ? '—' : speed.toStringAsFixed(0)} كم/س', style: const TextStyle(fontWeight: FontWeight.w800, color: Colors.white))),
                          Text(speed == null ? 'بانتظار GPS' : speed < 2.5 ? 'متوقف' : speed < 12 ? 'بطيء' : 'متحرك', style: const TextStyle(color: Color(0xff79b9ff), fontWeight: FontWeight.w800)),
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
        Text(value, textAlign: TextAlign.center, style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 13, color: Colors.white)),
        Text(label, textAlign: TextAlign.center, style: const TextStyle(fontSize: 11, color: Color(0xffc5d1da))),
      ],
    );
  }
}


/// Shared Track Maps renderer for manager and driver live tracking.
/// Uses the same MapLibre style as navigation; no second map provider is introduced.
class TrackMapLiveDriver {
  final String id;
  final String name;
  final double latitude;
  final double longitude;
  final String status;
  final double speedKmh;
  final double heading;
  final Color color;
  final String? avatarUrl;

  const TrackMapLiveDriver({
    required this.id,
    required this.name,
    required this.latitude,
    required this.longitude,
    required this.status,
    required this.speedKmh,
    required this.color,
    this.heading = 0,
    this.avatarUrl,
  });
}

class TrackMapRoadReport {
  final String id;
  final String type;
  final String status;
  final String bikerName;
  final double latitude;
  final double longitude;

  const TrackMapRoadReport({
    required this.id, required this.type, required this.status,
    required this.bikerName, required this.latitude, required this.longitude,
  });
}

class TrackMapsLiveMap extends StatefulWidget {
  final List<TrackMapLiveDriver> drivers;
  final List<TrackMapRoadReport> roadReports;
  final ValueChanged<TrackMapRoadReport>? onRoadReportTap;
  final String mapboxToken;
  final double? restaurantLatitude;
  final double? restaurantLongitude;
  final ValueChanged<TrackMapLiveDriver>? onDriverDetails;

  const TrackMapsLiveMap({
    super.key,
    required this.drivers,
    this.roadReports = const [],
    this.onRoadReportTap,
    this.mapboxToken = '',
    this.restaurantLatitude,
    this.restaurantLongitude,
    this.onDriverDetails,
  });

  @override
  State<TrackMapsLiveMap> createState() => _TrackMapsLiveMapState();
}

class _TrackMapsLiveMapState extends State<TrackMapsLiveMap> {
  static const LatLng _baghdad = LatLng(33.3152, 44.3661);
  String get _style => widget.mapboxToken.isNotEmpty
      ? 'https://api.mapbox.com/styles/v1/mapbox/streets-v12?access_token=${widget.mapboxToken}'
      : 'https://tiles.openfreemap.org/styles/liberty';

  MapLibreMapController? _map;
  final Map<String, Symbol> _driverSymbols = {};
  final Map<String, String> _symbolDriverIds = {};
  final Map<String, String> _avatarImageNames = {};
  final Map<String, String> _avatarUrls = {};
  final Map<String, Symbol> _roadReportSymbols = {};
  final Map<String, String> _symbolRoadReportIds = {};
  Symbol? _restaurantSymbol;
  bool _styleLoaded = false;
  bool _hasFitted = false;
  String _fitSignature = '';
  String? _selectedDriverId;
  String? _followingDriverId;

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
        for (final report in widget.roadReports)
          LatLng(report.latitude, report.longitude),
        if (widget.restaurantLatitude != null &&
            widget.restaurantLongitude != null)
          LatLng(widget.restaurantLatitude!, widget.restaurantLongitude!),
      ];

  String get _currentFitSignature {
    final ids = widget.drivers.map((driver) => driver.id).toList()..sort();
    return [
      ...ids,
      ...widget.roadReports.map((report) => 'report:${report.id}:${report.latitude}:${report.longitude}'),
      'restaurant:${widget.restaurantLatitude},${widget.restaurantLongitude}',
    ].join('|');
  }

  Future<Uint8List?> _makeCircularAvatar(String url) async {
    try {
      final response = await http.get(Uri.parse(url)).timeout(
        const Duration(seconds: 8),
      );
      if (response.statusCode != 200 || response.bodyBytes.isEmpty) return null;
      final codec = await ui.instantiateImageCodec(
        response.bodyBytes,
        targetWidth: 112,
        targetHeight: 112,
      );
      final frame = await codec.getNextFrame();
      final source = frame.image;
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder, const ui.Rect.fromLTWH(0, 0, 112, 112));
      final circle = ui.Path()..addOval(const ui.Rect.fromLTWH(2, 2, 108, 108));
      canvas.save();
      canvas.clipPath(circle);
      final side = math.min(source.width, source.height).toDouble();
      final sourceRect = ui.Rect.fromLTWH(
        (source.width - side) / 2,
        (source.height - side) / 2,
        side,
        side,
      );
      canvas.drawImageRect(
        source,
        sourceRect,
        const ui.Rect.fromLTWH(2, 2, 108, 108),
        ui.Paint()..isAntiAlias = true,
      );
      canvas.restore();
      canvas.drawCircle(
        const ui.Offset(56, 56),
        54,
        ui.Paint()
          ..color = Colors.white
          ..style = ui.PaintingStyle.stroke
          ..strokeWidth = 4,
      );
      final picture = recorder.endRecording();
      final image = await picture.toImage(112, 112);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      final bytes = data?.buffer.asUint8List();
      image.dispose();
      picture.dispose();
      source.dispose();
      codec.dispose();
      return bytes;
    } catch (_) {
      return null;
    }
  }

  Future<String?> _ensureAvatarImage(TrackMapLiveDriver driver) async {
    final url = driver.avatarUrl;
    if (url == null || url.isEmpty) return null;
    if (_avatarUrls[driver.id] == url &&
        _avatarImageNames.containsKey(driver.id)) {
      return _avatarImageNames[driver.id];
    }
    final bytes = await _makeCircularAvatar(url);
    if (bytes == null || _map == null) return null;
    final imageName = 'track-avatar-${driver.id.hashCode}-${url.hashCode}';
    try {
      await _map!.addImage(imageName, bytes);
      _avatarUrls[driver.id] = url;
      _avatarImageNames[driver.id] = imageName;
      return imageName;
    } catch (_) {
      return null;
    }
  }

  void _handleSymbolTap(Symbol symbol) {
    final reportId = _symbolRoadReportIds[symbol.id];
    if (reportId != null) {
      TrackMapRoadReport? report;
      for (final item in widget.roadReports) {
        if (item.id == reportId) { report = item; break; }
      }
      if (report != null) widget.onRoadReportTap?.call(report);
      return;
    }
    final id = _symbolDriverIds[symbol.id];
    if (id == null || !mounted) return;
    setState(() {
      _selectedDriverId = id;
      _followingDriverId = null;
    });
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
        _symbolDriverIds.remove(symbol.id);
        try { await map.removeSymbol(symbol); } catch (_) {}
      }
      _avatarImageNames.remove(id);
      _avatarUrls.remove(id);
      if (_selectedDriverId == id) _selectedDriverId = null;
      if (_followingDriverId == id) _followingDriverId = null;
    }

    for (final driver in widget.drivers) {
      final avatarName = await _ensureAvatarImage(driver);
      final speed = driver.speedKmh.isFinite
          ? '${driver.speedKmh.toStringAsFixed(0)} كم/س'
          : 'السرعة غير متاحة';
      final options = SymbolOptions(
        geometry: LatLng(driver.latitude, driver.longitude),
        iconImage: avatarName,
        iconSize: avatarName == null ? 0.0 : 0.72,
        iconRotate: driver.heading,
        iconAnchor: 'center',
        textField: avatarName == null
            ? '● ${driver.name}\n${driver.status} • $speed'
            : '${driver.name}\n${driver.status} • $speed',
        textSize: 11,
        textColor: _hex(driver.color),
        textHaloColor: '#FFFFFF',
        textHaloWidth: 2,
        textAnchor: 'top',
        textOffset: const Offset(0, 1.2),
      );
      final existing = _driverSymbols[driver.id];
      try {
        if (existing == null) {
          final created = await map.addSymbol(options);
          _driverSymbols[driver.id] = created;
          _symbolDriverIds[created.id] = driver.id;
        } else {
          await map.updateSymbol(existing, options);
        }
      } catch (_) {
        _driverSymbols.remove(driver.id);
        try {
          final created = await map.addSymbol(options);
          _driverSymbols[driver.id] = created;
          _symbolDriverIds[created.id] = driver.id;
        } catch (_) {}
      }
    }

    final activeReportIds = widget.roadReports.map((r) => r.id).toSet();
    for (final id in _roadReportSymbols.keys.where((id) => !activeReportIds.contains(id)).toList()) {
      final symbol = _roadReportSymbols.remove(id);
      if (symbol != null) {
        _symbolRoadReportIds.remove(symbol.id);
        try { await map.removeSymbol(symbol); } catch (_) {}
      }
    }
    for (final report in widget.roadReports) {
      final options = SymbolOptions(
        geometry: LatLng(report.latitude, report.longitude),
        textField: report.status == 'new' ? '⚠ بلاغ جديد' : '⚑ بلاغ',
        textSize: 13,
        textColor: report.status == 'new' ? '#B42318' : '#B45309',
        textHaloColor: '#FFFFFF',
        textHaloWidth: 3,
        textAnchor: 'bottom',
        textOffset: const Offset(0, 0.35),
      );
      final existing = _roadReportSymbols[report.id];
      try {
        if (existing == null) {
          final created = await map.addSymbol(options);
          _roadReportSymbols[report.id] = created;
          _symbolRoadReportIds[created.id] = report.id;
        } else {
          await map.updateSymbol(existing, options);
        }
      } catch (_) {
        _roadReportSymbols.remove(report.id);
        try {
          final created = await map.addSymbol(options);
          _roadReportSymbols[report.id] = created;
          _symbolRoadReportIds[created.id] = report.id;
        } catch (_) {}
      }
    }

    if (widget.restaurantLatitude != null &&
        widget.restaurantLongitude != null) {
      final options = SymbolOptions(
        geometry: LatLng(widget.restaurantLatitude!, widget.restaurantLongitude!),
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
        try { _restaurantSymbol = await map.addSymbol(options); } catch (_) {}
      }
    } else if (_restaurantSymbol != null) {
      try { await map.removeSymbol(_restaurantSymbol!); } catch (_) {}
      _restaurantSymbol = null;
    }

    final signature = _currentFitSignature;
    if (!_hasFitted || signature != _fitSignature) {
      _fitSignature = signature;
      _hasFitted = true;
      _fitKnownLocations();
    }
    await _followSelectedIfNeeded();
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
    var south = points.first.latitude, north = south;
    var west = points.first.longitude, east = west;
    for (final point in points.skip(1)) {
      south = math.min(south, point.latitude);
      north = math.max(north, point.latitude);
      west = math.min(west, point.longitude);
      east = math.max(east, point.longitude);
    }
    await map.animateCamera(
      CameraUpdate.newLatLngBounds(
        LatLngBounds(southwest: LatLng(south, west), northeast: LatLng(north, east)),
        left: 56, top: 56, right: 56, bottom: 56,
      ),
      duration: const Duration(milliseconds: 650),
    );
  }

  Future<void> _followSelectedIfNeeded() async {
    final id = _followingDriverId;
    if (id == null || _map == null) return;
    TrackMapLiveDriver? driver;
    for (final item in widget.drivers) {
      if (item.id == id) { driver = item; break; }
    }
    if (driver == null) return;
    await _map!.animateCamera(
      CameraUpdate.newCameraPosition(CameraPosition(
        target: LatLng(driver.latitude, driver.longitude),
        zoom: 17,
        bearing: driver.heading,
      )),
      duration: const Duration(milliseconds: 450),
    );
  }

  void _followSelected() {
    final id = _selectedDriverId;
    if (id == null) return;
    setState(() => _followingDriverId = _followingDriverId == id ? null : id);
    _followSelectedIfNeeded();
  }

  @override
  Widget build(BuildContext context) {
    final fallback = widget.restaurantLatitude != null &&
            widget.restaurantLongitude != null
        ? LatLng(widget.restaurantLatitude!, widget.restaurantLongitude!)
        : _baghdad;
    TrackMapLiveDriver? selected;
    for (final driver in widget.drivers) {
      if (driver.id == _selectedDriverId) { selected = driver; break; }
    }
    return Stack(children: [
      MapLibreMap(
        initialCameraPosition: CameraPosition(
          target: _knownPoints.isNotEmpty ? _knownPoints.first : fallback,
          zoom: 14,
        ),
        styleString: _style,
        onMapCreated: (controller) {
          _map = controller;
          controller.onSymbolTapped.add(_handleSymbolTap);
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
      if (selected != null)
        Positioned(
          left: 12, right: 12, bottom: 64,
          child: Card(
            elevation: 8,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(children: [
                CircleAvatar(
                  radius: 25,
                  backgroundImage: selected.avatarUrl == null || selected.avatarUrl!.isEmpty
                      ? null : NetworkImage(selected.avatarUrl!),
                  child: selected.avatarUrl == null || selected.avatarUrl!.isEmpty
                      ? const Icon(Icons.delivery_dining_rounded) : null,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: InkWell(
                    onTap: _followSelected,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(selected.name, style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 15)),
                        Text(
                          _followingDriverId == selected.id
                              ? 'الكاميرا تتبع المندوب واتجاهه'
                              : 'اضغط على الاسم لمتابعة المندوب',
                          style: const TextStyle(fontSize: 11),
                        ),
                      ],
                    ),
                  ),
                ),
                if (widget.onDriverDetails != null)
                  IconButton(
                    tooltip: 'تفاصيل الحركة',
                    onPressed: () => widget.onDriverDetails!(selected!),
                    icon: const Icon(Icons.info_outline_rounded),
                  ),
                IconButton(
                  tooltip: 'إغلاق البطاقة',
                  onPressed: () => setState(() {
                    _selectedDriverId = null;
                    _followingDriverId = null;
                  }),
                  icon: const Icon(Icons.close_rounded),
                ),
              ]),
            ),
          ),
        ),
      Positioned(
        right: 12, bottom: 12,
        child: FloatingActionButton.small(
          heroTag: 'track-maps-live-fit',
          tooltip: 'عرض المطعم والسائقين',
          onPressed: _fitKnownLocations,
          child: const Icon(Icons.center_focus_strong_rounded),
        ),
      ),
      Positioned(
        left: 12, bottom: 12,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(color: Colors.white.withOpacity(.94), borderRadius: BorderRadius.circular(10)),
          child: Text(
            'مباشر • ${widget.drivers.length} سائق على الخريطة',
            style: const TextStyle(color: Color(0xff173b2f), fontSize: 11, fontWeight: FontWeight.w800),
          ),
        ),
      ),
      if (!_styleLoaded) const Center(child: CircularProgressIndicator()),
    ]);
  }
}

/// Historical route viewer rendered with the same Track Maps style.
class TrackMapsRouteHistoryMap extends StatefulWidget {
  final List<LatLng> points;
  const TrackMapsRouteHistoryMap({super.key, required this.points});

  @override
  State<TrackMapsRouteHistoryMap> createState() => _TrackMapsRouteHistoryMapState();
}

class _TrackMapsRouteHistoryMapState extends State<TrackMapsRouteHistoryMap> {
  static const LatLng _fallback = LatLng(33.3152, 44.3661);
  MapLibreMapController? _map;
  bool _loaded = false;
  Line? _route;
  final List<Symbol> _markers = [];

  @override
  void didUpdateWidget(covariant TrackMapsRouteHistoryMap oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_loaded) WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _drawRoute();
    });
  }

  Future<void> _drawRoute() async {
    final map = _map;
    if (map == null || !_loaded || !mounted) return;
    if (_route != null) {
      try { await map.removeLine(_route!); } catch (_) {}
      _route = null;
    }
    for (final marker in _markers) {
      try { await map.removeSymbol(marker); } catch (_) {}
    }
    _markers.clear();
    if (widget.points.isEmpty) return;
    if (widget.points.length > 1) {
      _route = await map.addLine(LineOptions(
        geometry: widget.points, lineColor: '#1769C2', lineWidth: 5, lineOpacity: .9,
      ));
    }
    _markers.add(await map.addSymbol(SymbolOptions(
      geometry: widget.points.first, textField: 'بداية الحركة',
      textColor: '#169B62', textHaloColor: '#FFFFFF', textHaloWidth: 2, textSize: 12,
    )));
    if (widget.points.length > 1) {
      _markers.add(await map.addSymbol(SymbolOptions(
        geometry: widget.points.last, textField: 'آخر موقع',
        textColor: '#D64545', textHaloColor: '#FFFFFF', textHaloWidth: 2, textSize: 12,
      )));
    }
    if (widget.points.length == 1) {
      await map.animateCamera(CameraUpdate.newLatLngZoom(widget.points.first, 16));
    } else {
      var south = widget.points.first.latitude, north = south;
      var west = widget.points.first.longitude, east = west;
      for (final p in widget.points.skip(1)) {
        south = math.min(south, p.latitude); north = math.max(north, p.latitude);
        west = math.min(west, p.longitude); east = math.max(east, p.longitude);
      }
      await map.animateCamera(CameraUpdate.newLatLngBounds(
        LatLngBounds(southwest: LatLng(south, west), northeast: LatLng(north, east)),
        left: 40, top: 40, right: 40, bottom: 40,
      ));
    }
  }

  @override
  Widget build(BuildContext context) => Stack(children: [
    MapLibreMap(
      initialCameraPosition: CameraPosition(
        target: widget.points.isEmpty ? _fallback : widget.points.first, zoom: 14,
      ),
      styleString: 'https://tiles.openfreemap.org/styles/liberty',
      onMapCreated: (controller) => _map = controller,
      onStyleLoadedCallback: () {
        if (mounted) setState(() => _loaded = true);
        _drawRoute();
      },
      compassEnabled: true, rotateGesturesEnabled: true,
      zoomGesturesEnabled: true, scrollGesturesEnabled: true,
    ),
    if (!_loaded) const Center(child: CircularProgressIndicator()),
  ]);
}
