import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'geofence/geofence_core.dart';
import 'media/photo_cleanup.dart';
import 'screens/login_screen.dart';
import 'services/sync_service.dart';
import 'theme/app_theme.dart';
import 'widgets/responsive.dart';

void main() {
  // Every request to our server now carries the guard's location, so the SERVER can enforce the work zone.
  http.runWithClient(() {
    WidgetsFlutterBinding.ensureInitialized();
    SyncService().initialize();
    sweepOldPhotos(); // not awaited: must not delay the start
    runApp(const RakshakApp());
  }, () => GeoHeaderClient(IOClient()));
}

class RakshakApp extends StatelessWidget {
  const RakshakApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Rakshak Patrol',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(),
      // keeps layouts intact with very large system fonts, and covers the whole app with the work-zone lock when needed
      builder: (context, child) => GeofenceGate(child: clampTextScale(context, child)),
      home: const LoginScreen(),
    );
  }
}
