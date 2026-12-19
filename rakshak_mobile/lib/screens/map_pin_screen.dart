// PHASE20_PIN: choose a place on a map (used for gallery photos). IDENTICAL file in both apps.
// Free OpenStreetMap tiles through the flutter_map package. When the organisation uses geofencing the work zone
// is drawn in green and a pin can only be dropped inside it. Without geofencing the pin can be anywhere.
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';

import '../geofence/geofence_core.dart';

/// Card shown on the incident form when every photo comes from the gallery.
class GalleryPinCard extends StatelessWidget {
  const GalleryPinCard({super.key, required this.pin, required this.onPick, required this.onClear});
  final LatLng? pin;
  final VoidCallback onPick;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFFFFBEB),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0x80D97706)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.photo_library_outlined, size: 18, color: Color(0xFFD97706)),
              SizedBox(width: 8),
              Expanded(child: Text('Gallery photo', style: TextStyle(fontWeight: FontWeight.w800))),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            pin == null
                ? 'This photo was not taken now. If it was taken somewhere else, choose that place on the map. Otherwise your current location is sent.'
                : 'Location pinned on the map: ${pin!.latitude.toStringAsFixed(6)}, ${pin!.longitude.toStringAsFixed(6)}\nYour current location will not be sent.',
            style: const TextStyle(fontSize: 13),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              OutlinedButton.icon(
                onPressed: onPick,
                icon: const Icon(Icons.pin_drop_outlined),
                label: Text(pin == null ? 'Choose location on map' : 'Change pin'),
              ),
              if (pin != null) TextButton(onPressed: onClear, child: const Text('Remove pin')),
            ],
          ),
        ],
      ),
    );
  }
}

class MapPinScreen extends StatefulWidget {
  const MapPinScreen({super.key, this.policy});

  /// Work-zone policy of the organisation (null or not enforced = no limit).
  final GeoPolicy? policy;

  @override
  State<MapPinScreen> createState() => _MapPinScreenState();
}

class _MapPinScreenState extends State<MapPinScreen> {
  final MapController _map = MapController();
  LatLng? _pin;
  LatLng? _me;
  late final LatLng _start;
  late final double _startZoom;

  bool get _limited => widget.policy != null && widget.policy!.enforced && widget.policy!.fences.isNotEmpty;

  bool _inside(LatLng p) => !_limited || distanceOutsideAllZones(widget.policy!, p.latitude, p.longitude, 0) == null;

  @override
  void initState() {
    super.initState();
    if (_limited) {
      final f = widget.policy!.fences.first;
      _start = LatLng(f.lat, f.lng);
      _startZoom = 16;
    } else {
      _start = const LatLng(22.9734, 78.6569);
      _startZoom = 5;
    }
    _locateMe(announce: false);
  }

  Future<void> _locateMe({bool announce = true}) async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) return;
      var perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied) perm = await Geolocator.requestPermission();
      if (perm != LocationPermission.whileInUse && perm != LocationPermission.always) return;
      final p = await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.high,
        timeLimit: const Duration(seconds: 10),
      );
      final here = LatLng(p.latitude, p.longitude);
      if (!mounted) return;
      setState(() => _me = here);
      if (!_inside(here)) {
        if (announce) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('You are outside the work zone.')));
        }
        return;
      }
      try {
        _map.move(here, 17);
      } catch (_) {}
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final pin = _pin;
    final okPin = pin != null && _inside(pin);
    final List<Polygon> polygons = [];
    final List<CircleMarker> circles = [];
    if (_limited) {
      for (final f in widget.policy!.fences) {
        final b = f.boundary;
        if (b != null) {
          polygons.add(Polygon(
            points: b.map((p) => LatLng(p[0], p[1])).toList(),
            color: const Color(0x2216A34A),
            borderColor: const Color(0xFF16A34A),
            borderStrokeWidth: 2,
          ));
        } else {
          circles.add(CircleMarker(
            point: LatLng(f.lat, f.lng),
            radius: f.radiusM,
            useRadiusInMeter: true,
            color: const Color(0x2216A34A),
            borderColor: const Color(0xFF16A34A),
            borderStrokeWidth: 2,
          ));
        }
      }
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Choose incident location')),
      body: Column(
        children: [
          Container(
            width: double.infinity,
            color: const Color(0xFFEEF4FF),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Text(
              _limited
                  ? 'Tap inside the green work zone to drop the pin.'
                  : 'Tap the map to drop the pin where the incident happened.',
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
          ),
          Expanded(
            child: FlutterMap(
              mapController: _map,
              options: MapOptions(
                initialCenter: _start,
                initialZoom: _startZoom,
                minZoom: 3,
                maxZoom: 19,
                onTap: (tapPosition, point) => setState(() => _pin = point),
              ),
              children: [
                TileLayer(
                  urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                  userAgentPackageName: 'com.rakshak.incident.pin',
                ),
                if (polygons.isNotEmpty) PolygonLayer(polygons: polygons),
                if (circles.isNotEmpty) CircleLayer(circles: circles),
                MarkerLayer(
                  markers: [
                    if (_me != null)
                      Marker(
                        point: _me!,
                        width: 22,
                        height: 22,
                        child: Container(
                          decoration: BoxDecoration(
                            color: const Color(0xFF2563EB),
                            shape: BoxShape.circle,
                            border: Border.all(color: Colors.white, width: 3),
                          ),
                        ),
                      ),
                    if (pin != null)
                      Marker(
                        point: pin,
                        width: 44,
                        height: 44,
                        child: Transform.translate(
                          offset: const Offset(0, -20),
                          child: Icon(Icons.location_on, size: 44, color: okPin ? const Color(0xFFE11D48) : Colors.grey),
                        ),
                      ),
                  ],
                ),
                RichAttributionWidget(
                  attributions: [TextSourceAttribution('© OpenStreetMap contributors')],
                ),
              ],
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    pin == null
                        ? 'No pin yet.'
                        : (okPin
                            ? 'Pin: ${pin.latitude.toStringAsFixed(6)}, ${pin.longitude.toStringAsFixed(6)}'
                            : 'This place is outside your work zone. Choose a place inside the green area.'),
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: pin != null && !okPin ? const Color(0xFFE11D48) : const Color(0xFF0F172A),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      OutlinedButton.icon(
                        onPressed: _locateMe,
                        icon: const Icon(Icons.my_location),
                        label: const Text('My location'),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: ElevatedButton(
                          onPressed: okPin ? () => Navigator.pop(context, pin) : null,
                          style: ElevatedButton.styleFrom(
                            minimumSize: const Size.fromHeight(44),
                            backgroundColor: okPin ? const Color(0xFF2748D6) : const Color(0xFFE2E8F0),
                            foregroundColor: okPin ? Colors.white : const Color(0xFF475569),
                            disabledBackgroundColor: const Color(0xFFE2E8F0),
                            disabledForegroundColor: const Color(0xFF475569),
                            elevation: okPin ? 2 : 0,
                          ), // PHASE20_BTN
                          child: const Text('Use this location'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
