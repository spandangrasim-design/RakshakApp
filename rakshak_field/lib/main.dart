import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';

import 'api.dart';
import 'screens/onboarding_screen.dart';
import 'screens/routes_screen.dart';
import 'session.dart';
import 'theme/app_theme.dart';
import 'widgets/geofence_lock_screen.dart';
import 'widgets/responsive.dart';

final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();
final GlobalKey<_RakshakFieldAppState> appGateKey = GlobalKey<_RakshakFieldAppState>();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Session.load();

  Api.onUnauthorized = () {
    navigatorKey.currentState?.pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => const OnboardingScreen()),
      (route) => false,
    );
  };

  Api.onGeofenceLocked = (message, code) {
    appGateKey.currentState?.triggerLock(message, code);
  };

  runApp(RakshakFieldApp(key: appGateKey));
}

class RakshakFieldApp extends StatefulWidget {
  const RakshakFieldApp({super.key});

  @override
  State<RakshakFieldApp> createState() => _RakshakFieldAppState();
}

class _RakshakFieldAppState extends State<RakshakFieldApp> with WidgetsBindingObserver {
  bool _locked = false;
  bool _retrying = false;
  String _lockMessage = 'Access blocked outside the allowed geofence.';
  String? _lockCode;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (Session.signedIn) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _verifyLiveGeofence());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && Session.signedIn) {
      _verifyLiveGeofence();
    }
  }

  void triggerLock(String message, String? code) {
    if (!mounted) return;
    setState(() {
      _locked = true;
      _retrying = false;
      _lockMessage = message.isNotEmpty ? message : 'Access blocked outside the allowed geofence.';
      _lockCode = code;
    });
  }

  Future<void> _verifyLiveGeofence() async {
    if (!Session.signedIn || _retrying) return;
    setState(() => _retrying = true);
    try {
      if (!await Geolocator.isLocationServiceEnabled()) {
        triggerLock('Turn on GPS location services to use Rakshak Field.', 'GEOFENCE_MISSING_GPS');
        return;
      }
      var perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied) {
        perm = await Geolocator.requestPermission();
      }
      if (perm == LocationPermission.denied || perm == LocationPermission.deniedForever) {
        triggerLock('Location permission is required to verify your geofence boundary.', 'GEOFENCE_MISSING_GPS');
        return;
      }
      final pos = await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.high,
        timeLimit: const Duration(seconds: 15),
      );
      if (pos.isMocked) {
        triggerLock('Fake/mock GPS is not allowed. Disable mock location and tap Retry.', 'OUTSIDE_GEOFENCE');
        return;
      }
      await Api.checkGeofence(lat: pos.latitude, lng: pos.longitude);
      if (!mounted) return;
      setState(() {
        _locked = false;
        _retrying = false;
      });
    } on ApiException catch (e) {
      if (e.isGeofenceLock) {
        triggerLock(e.message, (e.body?['code'] ?? e.body?['error_code'])?.toString());
      } else if (mounted) {
        setState(() => _retrying = false);
      }
    } catch (_) {
      if (mounted) {
        setState(() => _retrying = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Rakshak Field',
      debugShowCheckedModeBanner: false,
      navigatorKey: navigatorKey,
      theme: AppTheme.light(),
      builder: (context, child) {
        final clamped = clampTextScale(context, child);
        if (_locked && Session.signedIn) {
          return GeofenceLockScreen(
            message: _lockMessage,
            code: _lockCode,
            retrying: _retrying,
            onRetry: _verifyLiveGeofence,
          );
        }
        return clamped;
      },
      home: Session.signedIn ? const RoutesScreen() : const OnboardingScreen(),
    );
  }
}
