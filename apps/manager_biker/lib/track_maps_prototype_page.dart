import 'package:flutter/material.dart';
import 'package:maplibre_gl/maplibre_gl.dart';

/// Isolated Track Maps proof of concept.
/// Uses a public demo style only for visual/integration testing; production
/// must switch to Track-hosted vector tiles and a Track style endpoint.
class TrackMapsPrototypePage extends StatefulWidget {
  const TrackMapsPrototypePage({super.key});

  @override
  State<TrackMapsPrototypePage> createState() => _TrackMapsPrototypePageState();
}

class _TrackMapsPrototypePageState extends State<TrackMapsPrototypePage> {
  static const LatLng baghdad = LatLng(33.3152, 44.3661);
  static const String demoStyle =
      'https://tiles.openfreemap.org/styles/liberty';

  MapLibreMapController? _controller;
  bool _styleLoaded = false;
  String? _mapError;

  void _onMapCreated(MapLibreMapController controller) {
    _controller = controller;
  }

  void _onStyleLoaded() {
    if (mounted) setState(() => _styleLoaded = true);
  }

  void _showMapError(Object error) {
    if (mounted) setState(() => _mapError = error.toString());
  }

  void _moveToBaghdad() {
    _controller?.moveCamera(
      CameraUpdate.newLatLngZoom(baghdad, 12),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Track Maps - نموذج تجريبي'),
        backgroundColor: const Color(0xff082d63),
        foregroundColor: Colors.white,
        actions: [
          IconButton(
            tooltip: 'العودة إلى بغداد',
            onPressed: _moveToBaghdad,
            icon: const Icon(Icons.my_location_rounded),
          ),
        ],
      ),
      body: Stack(
        children: [
          MapLibreMap(
            initialCameraPosition: const CameraPosition(
              target: baghdad,
              zoom: 11,
            ),
            styleString: demoStyle,
            onMapCreated: _onMapCreated,
            onStyleLoadedCallback: _onStyleLoaded,
            trackCameraPosition: false,
            compassEnabled: true,
            rotateGesturesEnabled: true,
            tiltGesturesEnabled: true,
            zoomGesturesEnabled: true,
            scrollGesturesEnabled: true,
            onMapError: (message) => _showMapError(message),
          ),
          Positioned(
            left: 12,
            right: 12,
            top: 12,
            child: Card(
              elevation: 3,
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Row(
                  children: [
                    const Icon(
                      Icons.map_rounded,
                      color: Color(0xff0879df),
                    ),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Track Maps',
                            style: TextStyle(fontWeight: FontWeight.w900),
                          ),
                          Text(
                            _mapError ??
                                (_styleLoaded
                                    ? 'تم تحميل نموذج الخريطة'
                                    : 'جارٍ تحميل خريطة بغداد...'),
                            style: const TextStyle(fontSize: 12),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                    if (!_styleLoaded && _mapError == null)
                      const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                  ],
                ),
              ),
            ),
          ),
          Positioned(
            right: 12,
            bottom: 18,
            child: FloatingActionButton.small(
              heroTag: 'track-maps-baghdad-center',
              onPressed: _moveToBaghdad,
              tooltip: 'العودة إلى بغداد',
              child: const Icon(Icons.center_focus_strong_rounded),
            ),
          ),
          Positioned(
            left: 12,
            bottom: 18,
            child: SafeArea(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: Colors.white.withOpacity(.92),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: const Text(
                  '© OpenStreetMap contributors',
                  style: TextStyle(fontSize: 10, color: Colors.black87),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
