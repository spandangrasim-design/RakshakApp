import 'package:flutter/material.dart';

class GeofenceLockScreen extends StatelessWidget {
  final String message;
  final String? code;
  final bool retrying;
  final Future<void> Function() onRetry;
  final VoidCallback? onDismiss;

  const GeofenceLockScreen({
    super.key,
    required this.message,
    this.code,
    this.retrying = false,
    required this.onRetry,
    this.onDismiss,
  });

  static bool isGeofenceError(int? status, String message, Map<String, dynamic>? body) {
    if (status != 403) return false;
    final errCode = (body?['code'] ?? body?['error_code'] ?? '').toString().toUpperCase();
    if (errCode == 'OUTSIDE_GEOFENCE' || errCode == 'GEOFENCE_MISSING_GPS' || errCode.contains('GEOFENCE')) {
      return true;
    }
    final lower = message.toLowerCase();
    return lower.contains('geofence') || lower.contains('boundary') || lower.contains('gps coordinates are required');
  }

  @override
  Widget build(BuildContext context) {
    final isMissingGps = (code ?? '').toUpperCase() == 'GEOFENCE_MISSING_GPS';

    return Scaffold(
      backgroundColor: const Color(0xFF0F172A),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                width: 84,
                height: 84,
                decoration: BoxDecoration(
                  color: const Color(0xFFDC2626).withOpacity(0.16),
                  shape: BoxShape.circle,
                  border: Border.all(color: const Color(0xFFEF4444), width: 2),
                ),
                child: Icon(
                  isMissingGps ? Icons.gps_off_rounded : Icons.location_off_rounded,
                  size: 42,
                  color: const Color(0xFFF87171),
                ),
              ),
              const SizedBox(height: 24),
              Text(
                isMissingGps ? 'GPS Required for Geofence' : 'Outside Geofence Area',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 22,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                message.isNotEmpty
                    ? message
                    : 'Operations are locked because your location is outside the allowed boundary.',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Color(0xFFCBD5E1),
                  fontSize: 15,
                  height: 1.45,
                ),
              ),
              const SizedBox(height: 32),
              SizedBox(
                width: double.infinity,
                height: 52,
                child: ElevatedButton.icon(
                  onPressed: retrying
                      ? null
                      : () async {
                          await onRetry();
                        },
                  icon: retrying
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                        )
                      : const Icon(Icons.refresh_rounded),
                  label: Text(
                    retrying ? 'Checking Location...' : 'Retry',
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                  ),
                ),
              ),
              if (onDismiss != null) ...[
                const SizedBox(height: 12),
                TextButton(
                  onPressed: retrying ? null : onDismiss,
                  child: const Text(
                    'Close Lock Screen',
                    style: TextStyle(color: Color(0xFF94A3B8)),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
