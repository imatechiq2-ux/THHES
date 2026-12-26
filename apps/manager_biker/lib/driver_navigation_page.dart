import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:flutter_tts/flutter_tts.dart';

class DriverNavigationPage extends StatefulWidget {
  final String mapboxToken;
  const DriverNavigationPage({super.key, required this.mapboxToken});
  @override
  State<DriverNavigationPage> createState() => _DriverNavigationPageState();
}

class _DriverNavigationPageState extends State<DriverNavigationPage> {
  final MapController map = MapController();
  final TextEditingController search = TextEditingController();
  final FlutterTts tts = FlutterTts();
  StreamSubscription<Position>? gps;
  Position? current;
  Map<String, dynamic>? destination;
  List<LatLng> route = [];
  List<Map<String, dynamic>> steps = [];
  double? distanceMeters, durationSeconds;
  int nextStep = 0;
  String? _nextInstruction;
  double? _nextInstructionMeters;
  bool busy = false, navigating = false, locating = true;
  DateTime? lastReroute;
  int _offRouteReadings = 0;
  LatLng? _displayPosition;
  String? error;

  @override
  void initState() {
    super.initState();
    _startLocation();
    tts.setLanguage('ar');
    tts.setSpeechRate(.48);
  }

  // Visual-only map matching: project the GPS fix onto the nearest
  // segment of the active route, but never snap when the route is far away.
  LatLng _positionForDisplay(Position p) {
    final raw = LatLng(p.latitude, p.longitude);
    if (!navigating || route.length < 2) return raw;

    final latitudeScale = 111320.0;
    final longitudeScale = 111320.0 * math.cos(p.latitude * math.pi / 180);
    var bestDistance = double.infinity;
    LatLng? bestPoint;

    for (var i = 0; i < route.length - 1; i++) {
      final a = route[i];
      final b = route[i + 1];
      final ax = (a.longitude - p.longitude) * longitudeScale;
      final ay = (a.latitude - p.latitude) * latitudeScale;
      final bx = (b.longitude - p.longitude) * longitudeScale;
      final by = (b.latitude - p.latitude) * latitudeScale;
      final dx = bx - ax;
      final dy = by - ay;
      final lengthSquared = dx * dx + dy * dy;
      final t = (lengthSquared == 0
          ? 0.0
          : ((-ax * dx - ay * dy) / lengthSquared).clamp(0.0, 1.0)).toDouble();
      final x = ax + t * dx;
      final y = ay + t * dy;
      final distance = math.sqrt(x * x + y * y);
      if (distance < bestDistance) {
        bestDistance = distance;
        bestPoint = LatLng(
          p.latitude + y / latitudeScale,
          p.longitude + x / longitudeScale,
        );
      }
    }
    return bestDistance <= 25 ? (bestPoint ?? raw) : raw;
  }

  Future<void> _startLocation() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) {
        throw Exception('فعّل خدمة الموقع GPS أولاً.');
      }
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) permission = await Geolocator.requestPermission();
      if (permission == LocationPermission.denied || permission == LocationPermission.deniedForever) {
        throw Exception('اسمح للتطبيق بالوصول إلى الموقع لاستخدام الملاحة.');
      }
      final first = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.bestForNavigation,
          timeLimit: Duration(seconds: 15),
        ),
      );
      if (first.accuracy > 50) {
        throw Exception('دقة GPS الحالية ضعيفة (${first.accuracy.toStringAsFixed(0)} متر). انتقل إلى مكان مفتوح ثم أعد المحاولة.');
      }
      if (!mounted) return;
      setState(() { current = first; _displayPosition = LatLng(first.latitude, first.longitude); locating = false; });
      map.move(LatLng(first.latitude, first.longitude), 15);
      gps = Geolocator.getPositionStream(locationSettings: const LocationSettings(accuracy: LocationAccuracy.bestForNavigation, distanceFilter: 3))
          .listen((p) {
            // Ignore poor fixes instead of snapping the rider to a misleading road.
            if (p.accuracy > 35) return;
            current = p;
            _displayPosition = _positionForDisplay(p);
            _guide(p);
            _checkReroute(p);
            // Keep the driver centered and orient the map in the direction
            // of travel while navigation is active.
            if (navigating) {
              map.move(_displayPosition ?? LatLng(p.latitude, p.longitude), 17);
              if (p.heading.isFinite && p.heading >= 0 && p.speed >= 1.2) {
                map.rotate(360 - p.heading);
              }
            }
            if (mounted) setState(() {});
          });
    } catch (e) {
      if (mounted) setState(() { error = e.toString(); locating = false; });
    }
  }

  Future<void> _search() async {
    final q = search.text.trim();
    if (q.isEmpty) return;
    if (widget.mapboxToken.isEmpty) { setState(() => error = 'مفتاح الخرائط غير مضبوط.'); return; }
    setState(() { busy = true; error = null; });
    try {
      final uri = Uri.https('api.mapbox.com', '/geocoding/v5/mapbox.places/' + Uri.encodeComponent(q) + '.json', {
        'access_token': widget.mapboxToken, 'language': 'ar', 'country': 'IQ', 'limit': '8', 'autocomplete': 'true',
        if (current != null) 'proximity': '${current!.longitude},${current!.latitude}',
      });
      final response = await http.get(uri).timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) throw Exception('تعذر البحث عن المكان.');
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final features = List<Map<String, dynamic>>.from(data['features'] ?? []);
      if (!mounted) return;
      if (features.isEmpty) { setState(() => error = 'لم نعثر على نتائج. جرّب كتابة اسم أو عنوان أوضح.'); return; }
      final chosen = await showModalBottomSheet<Map<String, dynamic>>(
        context: context, isScrollControlled: true,
        builder: (ctx) => SafeArea(child: ListView(shrinkWrap: true, padding: const EdgeInsets.all(16), children: [
          const Text('اختر وجهتك', style: TextStyle(fontSize: 19, fontWeight: FontWeight.w900)),
          ...features.map((f) {
            final center = List<num>.from(f['center'] ?? [0, 0]);
            return ListTile(
              leading: const Icon(Icons.place_outlined),
              title: Text((f['text_ar'] ?? f['text'] ?? 'مكان').toString()),
              subtitle: Text((f['place_name_ar'] ?? f['place_name'] ?? '').toString(), maxLines: 2, overflow: TextOverflow.ellipsis),
              onTap: () => Navigator.pop(ctx, {
                'name': (f['place_name_ar'] ?? f['place_name'] ?? f['text'] ?? 'الوجهة').toString(),
                'point': LatLng(center[1].toDouble(), center[0].toDouble())
              }),
            );
          }),
        ])),
      );
      if (chosen != null) { destination = chosen; await _buildRoute(); }
    } catch (e) {
      if (mounted) setState(() => error = 'تعذر البحث: ' + e.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<Map<String, dynamic>?> _chooseRoute(
    List<Map<String, dynamic>> routes,
  ) async {
    if (routes.length == 1) return routes.first;
    return showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'اختر مسار الرحلة',
                style: TextStyle(fontSize: 19, fontWeight: FontWeight.w900),
              ),
              const SizedBox(height: 8),
              ...routes.asMap().entries.map((entry) {
                final route = entry.value;
                final distance = ((route['distance'] as num?) ?? 0).toDouble();
                final duration = ((route['duration'] as num?) ?? 0).toDouble();
                final minutes = (duration / 60).ceil();
                final km = (distance / 1000).toStringAsFixed(1);
                final label = entry.key == 0 ? 'المسار المقترح' : 'مسار بديل ${entry.key}';
                return Card(
                  child: ListTile(
                    leading: Icon(
                      entry.key == 0 ? Icons.route_rounded : Icons.alt_route_rounded,
                      color: const Color(0xff1675d1),
                    ),
                    title: Text(label, style: const TextStyle(fontWeight: FontWeight.w800)),
                    subtitle: Text('$km كم • $minutes دقيقة تقريباً'),
                    trailing: const Icon(Icons.chevron_left_rounded),
                    onTap: () => Navigator.pop(ctx, route),
                  ),
                );
              }),
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('إلغاء'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _buildRoute({bool announce = true, bool askForRouteChoice = true}) async {
    if (current == null || destination == null) return;
    setState(() => busy = true);
    try {
      final p = destination!['point'] as LatLng;
      final start = current!.longitude.toString() + ',' + current!.latitude.toString();
      final end = p.longitude.toString() + ',' + p.latitude.toString();
      final uri = Uri.https('api.mapbox.com', '/directions/v5/mapbox/driving/' + start + ';' + end, {
        'access_token': widget.mapboxToken, 'geometries': 'geojson', 'overview': 'full',
        'steps': 'true', 'voice_instructions': 'true', 'language': 'ar', 'alternatives': 'true'
      });
      final response = await http.get(uri).timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) throw Exception('خدمة المسارات غير متاحة حالياً.');
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final routes = List<Map<String, dynamic>>.from(data['routes'] ?? []);
      if (routes.isEmpty) throw Exception('لا يوجد مسار قيادة متاح لهذه الوجهة.');
      final Map<String, dynamic>? r;
      if (askForRouteChoice) {
        r = await _chooseRoute(routes);
      } else {
        // During automatic rerouting, avoid interrupting the rider with a
        // modal. Select the route with the shortest reported travel time.
        routes.sort((a, b) =>
            ((a['duration'] as num?) ?? double.infinity)
                .compareTo((b['duration'] as num?) ?? double.infinity));
        r = routes.first;
      }
      if (r == null || !mounted) return;
      final selectedRoute = r;
      final geometry = Map<String, dynamic>.from(selectedRoute['geometry']);
      final coords = List<List<dynamic>>.from(geometry['coordinates'] ?? []);
      final points = coords.map((c) => LatLng((c[1] as num).toDouble(), (c[0] as num).toDouble())).toList();
      final legs = List<Map<String, dynamic>>.from(r['legs'] ?? []);
      final routeSteps = legs.isEmpty ? <Map<String, dynamic>>[] : List<Map<String, dynamic>>.from(legs.first['steps'] ?? []);
      if (!mounted) return;
      setState(() {
        route = points; steps = routeSteps; distanceMeters = (selectedRoute['distance'] as num).toDouble();
        durationSeconds = (selectedRoute['duration'] as num).toDouble(); nextStep = 0; navigating = true; error = null;
      });
      if (points.isNotEmpty) map.fitCamera(CameraFit.coordinates(coordinates: points, padding: const EdgeInsets.all(48), maxZoom: 16));
      if (announce) await tts.speak('تم تحديد المسار إلى ' + destination!['name'].toString() + '. اتبع الطريق بحذر.');
    } catch (e) {
      if (mounted) setState(() => error = 'تعذر إعداد المسار: ' + e.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _guide(Position p) async {
    if (!navigating || nextStep >= steps.length) return;
    final maneuver = Map<String, dynamic>.from(steps[nextStep]['maneuver'] ?? {});
    final loc = List<num>.from(maneuver['location'] ?? []);
    if (loc.length < 2) return;
    final meters = Geolocator.distanceBetween(p.latitude, p.longitude, loc[1].toDouble(), loc[0].toDouble());
    final voices = List<Map<String, dynamic>>.from(steps[nextStep]['voiceInstructions'] ?? []);
    final instruction = voices.isNotEmpty
        ? (voices.first['announcement'] ?? 'تابع الطريق').toString()
        : (maneuver['instruction'] ?? 'تابع الطريق').toString();
    _nextInstruction = instruction;
    _nextInstructionMeters = meters;
    if (meters < 65) {
      nextStep++;
      await tts.speak(instruction);
      if (nextStep < steps.length) {
        final nextManeuver = Map<String, dynamic>.from(steps[nextStep]['maneuver'] ?? {});
        _nextInstruction = (nextManeuver['instruction'] ?? 'تابع الطريق').toString();
        _nextInstructionMeters = null;
      } else {
        _nextInstruction = 'وصلت إلى وجهتك';
        _nextInstructionMeters = 0;
      }
    }
  }

  Future<void> _checkReroute(Position p) async {
    if (!navigating || route.isEmpty || busy) return;
    final now = DateTime.now();
    if (lastReroute != null && now.difference(lastReroute!).inSeconds < 20) return;
    var nearest = double.infinity;
    for (final point in route) {
      final d = Geolocator.distanceBetween(p.latitude, p.longitude, point.latitude, point.longitude);
      if (d < nearest) nearest = d;
    }
    // Require consecutive accurate fixes outside the route to avoid GPS drift.
    if (nearest > 90) {
      _offRouteReadings++;
    } else {
      _offRouteReadings = 0;
    }
    if (_offRouteReadings >= 3) {
      lastReroute = now;
      _offRouteReadings = 0;
      await _buildRoute(announce: false, askForRouteChoice: false);
    }
  }

  Future<void> _stop() async {
    await tts.stop();
    if (mounted) setState(() {
      navigating = false; route = []; steps = []; destination = null;
      _displayPosition = current == null ? null : LatLng(current!.latitude, current!.longitude);
      _offRouteReadings = 0;
      distanceMeters = null; durationSeconds = null; nextStep = 0;
      _nextInstruction = null; _nextInstructionMeters = null;
    });
  }

  @override
  void dispose() {
    gps?.cancel(); search.dispose(); tts.stop(); super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final center = _displayPosition ?? (current == null ? const LatLng(33.3152, 44.3661) : LatLng(current!.latitude, current!.longitude));
    final tiles = widget.mapboxToken.isNotEmpty
        ? 'https://api.mapbox.com/styles/v1/mapbox/streets-v12/tiles/256/{z}/{x}/{y}?access_token=' + widget.mapboxToken
        : 'https://tile.openstreetmap.org/{z}/{x}/{y}.png';
    return Scaffold(
      appBar: AppBar(title: const Text('الملاحة الشخصية'), actions: [
        if (navigating) IconButton(onPressed: _stop, tooltip: 'إيقاف الملاحة', icon: const Icon(Icons.stop_circle_outlined))
      ]),
      body: Column(children: [
        Padding(padding: const EdgeInsets.all(12), child: Column(children: [
          TextField(controller: search, textInputAction: TextInputAction.search, onSubmitted: (_) => _search(),
            decoration: InputDecoration(hintText: 'ابحث عن وجهتك في العراق', prefixIcon: const Icon(Icons.search),
              suffixIcon: IconButton(onPressed: busy ? null : _search, icon: const Icon(Icons.arrow_forward_rounded)))),
          if (destination != null) ListTile(
            contentPadding: EdgeInsets.zero, leading: const Icon(Icons.flag_rounded, color: Colors.red),
            title: Text(destination!['name'].toString(), maxLines: 2, overflow: TextOverflow.ellipsis),
            subtitle: distanceMeters == null ? null : Text('المسافة ' + (distanceMeters! / 1000).toStringAsFixed(1) + ' كم • الوقت التقريبي ' + (durationSeconds! / 60).round().toString() + ' دقيقة • دقة GPS ±' + (current?.accuracy ?? 0).toStringAsFixed(0) + ' م'),
            trailing: TextButton(onPressed: _stop, child: const Text('إلغاء')),
          ),
          if (busy) const LinearProgressIndicator(),
          if (error != null) Align(alignment: Alignment.centerRight, child: Text(error!, style: const TextStyle(color: Colors.red))),
          if (navigating && _nextInstruction != null)
            Card(
              margin: const EdgeInsets.only(top: 8),
              child: ListTile(
                leading: const Icon(Icons.turn_right_rounded, color: Color(0xff1675d1), size: 30),
                title: Text(_nextInstruction!, maxLines: 2, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w800)),
                subtitle: Text(_nextInstructionMeters == null
                    ? 'التوجيه التالي'
                    : _nextInstructionMeters! < 1000
                        ? 'بعد ' + _nextInstructionMeters!.round().toString() + ' متر'
                        : 'بعد ' + (_nextInstructionMeters! / 1000).toStringAsFixed(1) + ' كم'),
              ),
            ),
          if (navigating) const Align(alignment: Alignment.centerRight, child: Text('الإرشاد الصوتي باللغة العربية مفعّل', style: TextStyle(color: Color(0xff1675d1), fontWeight: FontWeight.w700))),
        ])),
        Expanded(child: Stack(children: [
          FlutterMap(mapController: map, options: MapOptions(initialCenter: center, initialZoom: 14, interactionOptions: const InteractionOptions(flags: InteractiveFlag.all)),
            children: [
              TileLayer(urlTemplate: tiles, userAgentPackageName: 'com.track.biker', maxZoom: 19),
              if (route.length > 1) PolylineLayer(polylines: [Polyline(points: route, color: const Color(0xff1675d1), strokeWidth: 6)]),
              MarkerLayer(markers: [
                if (current != null) Marker(point: center, width: 42, height: 42, child: Container(
                  decoration: BoxDecoration(color: Colors.white, shape: BoxShape.circle, border: Border.all(color: const Color(0xff16834a), width: 3)),
                  child: const Icon(Icons.navigation_rounded, color: Color(0xff16834a))),
                ),
                if (destination != null) Marker(point: destination!['point'] as LatLng, width: 44, height: 50,
                  child: const Icon(Icons.location_pin, color: Color(0xffd94841), size: 46)),
              ]),
              RichAttributionWidget(attributions: const [TextSourceAttribution('© Mapbox © OpenStreetMap')]),
            ]),
          Positioned(right: 12, bottom: 12, child: FloatingActionButton.small(
            heroTag: 'navigation-my-location', onPressed: current == null ? null : () => map.move(center, 16),
            child: const Icon(Icons.my_location_rounded))),
          if (locating) const Center(child: CircularProgressIndicator()),
        ])),
        Padding(padding: const EdgeInsets.all(10), child: Text(
          'اختر وجهتك قبل الانطلاق. لا تستخدم الهاتف أثناء القيادة.',
          style: Theme.of(context).textTheme.bodySmall, textAlign: TextAlign.center)),
      ]),
    );
  }
}
