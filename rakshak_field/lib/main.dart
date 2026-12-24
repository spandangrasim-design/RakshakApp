import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'api.dart';
import 'config.dart';
import 'geofence/geofence_core.dart';
import 'media/photo_cleanup.dart';
import 'screens/onboarding_screen.dart';
import 'screens/routes_screen.dart';
import 'session.dart';
import 'theme/app_theme.dart';
import 'widgets/responsive.dart';

final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

Future<void> main() async {
  // Every request to our server now carries the guard's location, so the SERVER can enforce the work zone.
  await http.runWithClient(() async {
    WidgetsFlutterBinding.ensureInitialized();
    sweepOldPhotos(); // not awaited: must not delay the start
    await Session.load();

    Api.onUnauthorized = () {
      GeofenceService.instance.stop();
      navigatorKey.currentState?.pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => const OnboardingScreen()),
        (route) => false,
      );
    };

    // The server refused an action because the guard is outside the work zone: lock the whole app now.
    Api.onGeofenceLocked = (message, code) {
      GeofenceService.instance.forceLock(message, code);
    };

    if (Session.signedIn) {
      GeofenceService.instance.start(
        apiBase: AppConfig.apiBase,
        tokenProvider: () async => Session.token,
        appBuild: 'field',
      );
    }

    runApp(const RakshakFieldApp());
  }, () => GeoHeaderClient(IOClient()));
}

class RakshakFieldApp extends StatelessWidget {
  const RakshakFieldApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Rakshak Field',
      debugShowCheckedModeBanner: false,
      navigatorKey: navigatorKey,
      theme: AppTheme.light(),
      builder: (context, child) => GeofenceGate(child: clampTextScale(context, child)),
      home: Session.signedIn ? const RoutesScreen() : const OnboardingScreen(),
    );
  }
}
