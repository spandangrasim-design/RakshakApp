import 'package:flutter/material.dart';

import '../geofence/geofence_core.dart';
import '../theme/app_theme.dart';

/// Small status pill for the home screen: tells the guard at a glance whether they are inside the work zone.
/// Invisible when the industry does not use geofencing or no GPS fix is available yet.
class ZoneChip extends StatelessWidget {
  const ZoneChip({super.key});

  static String _distance(int m) => m >= 1000 ? '${(m / 1000).toStringAsFixed(1)} km' : '$m m';

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ZoneStatus?>(
      valueListenable: GeofenceService.instance.zone,
      builder: (context, z, _) {
        if (z == null) return const SizedBox.shrink();
        final ok = z.inside;
        final color = ok ? AppColors.okDark : const Color(0xFFB45309);
        final bg = ok ? AppColors.okSoft : AppColors.warnSoft;
        final text = ok ? 'Inside work zone' : 'Outside work zone  -  ${_distance(z.distanceM ?? 0)} away';
        return Align(
          alignment: Alignment.centerLeft,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(0, 4, 0, 10),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(24), border: Border.all(color: color.withAlpha(90))),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(ok ? Icons.check_circle : Icons.location_off, size: 20, color: color),
                  const SizedBox(width: 8),
                  Flexible(child: Text(text, style: TextStyle(color: color, fontWeight: FontWeight.w700, fontSize: 14))),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
