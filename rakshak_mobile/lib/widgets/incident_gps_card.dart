import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';

class IncidentGpsController extends ChangeNotifier {
  Map<String, dynamic> data = {'gps_status': 'UNAVAILABLE'};
  Future<Map<String, dynamic>>? _pending;
  bool _disposed = false;
  bool get busy => _pending != null;

  Future<Map<String, dynamic>> refresh() {
    if (_pending != null) return _pending!;
    final future = _capture();
    _pending = future;
    if (!_disposed) notifyListeners();
    return future;
  }

  Future<Map<String, dynamic>> _capture() async {
    try {
      data = await _read();
      return Map<String, dynamic>.of(data);
    } finally {
      _pending = null;
      if (!_disposed) notifyListeners();
    }
  }

  Future<Map<String, dynamic>> forSubmission() async {
    if (_pending != null) await _pending;
    final captured =
        DateTime.tryParse(data['gps_captured_at']?.toString() ?? '');
    final age = captured == null ? null : DateTime.now().difference(captured);
    if (age != null &&
        !age.isNegative &&
        age <= const Duration(seconds: 30) &&
        data['gps_status'] == 'CAPTURED') {
      return Map<String, dynamic>.of(data);
    }
    return refresh();
  }

  Future<Map<String, dynamic>> _read() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled())
        return {'gps_status': 'LOCATION_DISABLED'};
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied)
        permission = await Geolocator.requestPermission();
      if (permission != LocationPermission.whileInUse &&
          permission != LocationPermission.always)
        return {'gps_status': 'PERMISSION_DENIED'};
      final p = await Geolocator.getCurrentPosition(
          desiredAccuracy: LocationAccuracy.high,
          timeLimit: const Duration(seconds: 15));
      return {
        'gps_latitude': p.latitude,
        'gps_longitude': p.longitude,
        'gps_accuracy_m': p.accuracy,
        'gps_captured_at': p.timestamp.toUtc().toIso8601String(),
        'gps_status': p.accuracy > 50 ? 'LOW_ACCURACY' : 'CAPTURED'
      };
    } catch (_) {
      return {'gps_status': 'UNAVAILABLE'};
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

class IncidentGpsCard extends StatelessWidget {
  const IncidentGpsCard(
      {super.key, required this.controller, required this.locked});
  final IncidentGpsController controller;
  final bool locked;
  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: controller,
        builder: (context, _) {
          final d = controller.data;
          final status = d['gps_status'];
          final accuracy = d['gps_accuracy_m'] as num?;
          final captured =
              DateTime.tryParse(d['gps_captured_at']?.toString() ?? '');
          final busy = controller.busy;
          final quality = accuracy == null
              ? ''
              : accuracy <= 10
                  ? 'Excellent'
                  : accuracy <= 25
                      ? 'Good'
                      : accuracy <= 50
                          ? 'Moderate'
                          : 'Low accuracy';
          final color = busy
              ? Colors.blue
              : accuracy == null || accuracy > 50
                  ? Colors.red
                  : accuracy > 25
                      ? Colors.orange.shade800
                      : Colors.green.shade700;
          final label = busy
              ? 'Capturing GPS...'
              : status == 'LOCATION_DISABLED'
                  ? 'Location services disabled'
                  : status == 'PERMISSION_DENIED'
                      ? 'Location permission required'
                      : accuracy == null
                          ? 'GPS unavailable'
                          : quality;
          return Card(
              child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Row(children: [
                        Icon(Icons.location_on_outlined),
                        SizedBox(width: 8),
                        Expanded(
                            child: Text('Incident GPS Location',
                                style: TextStyle(fontWeight: FontWeight.bold)))
                      ]),
                      const SizedBox(height: 8),
                      Text(label,
                          style: TextStyle(
                              color: color, fontWeight: FontWeight.bold)),
                      if (busy) const LinearProgressIndicator(),
                      if (!busy && accuracy != null) ...[
                        Text(
                            'Estimated accuracy: ± ${accuracy.toStringAsFixed(1)} m'),
                        Text('Latitude: ${d['gps_latitude']}'),
                        Text('Longitude: ${d['gps_longitude']}'),
                        if (captured != null)
                          Text(
                              'Captured: ${captured.toLocal().toString().split('.').first} (device time)'),
                      ],
                      const Text(
                          'Location is refreshed when needed at submission. You can report even if GPS is unavailable.'),
                      Wrap(spacing: 8, children: [
                        TextButton.icon(
                            onPressed: locked || busy
                                ? null
                                : () {
                                    controller.refresh();
                                  },
                            icon: const Icon(Icons.refresh),
                            label: const Text('Refresh GPS')),
                        if (status == 'LOCATION_DISABLED')
                          TextButton(
                              onPressed: locked || busy
                                  ? null
                                  : () {
                                      Geolocator.openLocationSettings();
                                    },
                              child: const Text('Location settings')),
                        if (status == 'PERMISSION_DENIED')
                          TextButton(
                              onPressed: locked || busy
                                  ? null
                                  : () {
                                      Geolocator.openAppSettings();
                                    },
                              child: const Text('App settings')),
                      ]),
                    ],
                  )));
        },
      );
}
