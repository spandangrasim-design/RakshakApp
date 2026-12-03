import 'dart:convert';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/token_store.dart';
import 'package:system_clock/system_clock.dart';
import 'package:uuid/uuid.dart';

import '../config/api_config.dart';
import '../media/photo_stamp.dart';
import '../services/api_client.dart';
import '../services/local_db_service.dart';
import '../services/sync_service.dart';

class LockedCameraScreen extends StatefulWidget {
  final String checkpointId;
  final double expectedLat;
  final double expectedLng;
  final String signature;
  final String? checkpointName;

  const LockedCameraScreen({
    super.key,
    required this.checkpointId,
    required this.expectedLat,
    required this.expectedLng,
    required this.signature,
    this.checkpointName,
  });

  @override
  State<LockedCameraScreen> createState() => _LockedCameraScreenState();
}

class _LockedCameraScreenState extends State<LockedCameraScreen> {
  List<CameraDescription> _availableCameras = [];
  CameraController? _cameraController;
  Position? _guardPosition;
  bool _isInitializing = true;
  bool _isSubmitting = false;
  String? _cameraError;
  String _guardName = '';
  String _industry = '';

  // 2-Step Protocol:
  // Step 1: Guard Selfie (Front Camera)
  // Step 2: Location / Checkpoint Proof (Rear Camera)
  int _currentStep = 1;
  String? _selfieBase64;
  String? _locationBase64;

  @override
  void initState() {
    super.initState();
    _initializeHardware();
  }

  Future<void> _initializeHardware() async {
    try {
      final sp = await SharedPreferences.getInstance();
      _guardName = sp.getString('guard_name') ?? '';
      _industry = sp.getString('tenant_name') ?? '';
    } catch (_) {}
    try {
      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }

      if (permission == LocationPermission.whileInUse ||
          permission == LocationPermission.always) {
        try {
          _guardPosition = await Geolocator.getCurrentPosition(
            desiredAccuracy: LocationAccuracy.high,
            timeLimit: const Duration(seconds: 10),
          );
        } catch (e) {
          debugPrint('GPS wait failed: $e');
          try {
            _guardPosition = await Geolocator.getLastKnownPosition();
          } catch (_) {}
        }
      }

      _availableCameras = await availableCameras();
    } catch (e) {
      debugPrint('Hardware Init Error: $e');
    }
    // The camera is set up separately so a GPS or permission problem can never leave it stuck
    await _setupCameraForStep(_currentStep);
    if (mounted) setState(() => _isInitializing = false);
  }

  Future<void> _setupCameraForStep(int step) async {
    if (mounted) setState(() => _cameraError = null);
    if (_availableCameras.isEmpty) {
      if (mounted) setState(() => _cameraError = 'No camera was found on this phone.');
      return;
    }

    final targetDirection =
        step == 1 ? CameraLensDirection.front : CameraLensDirection.back;

    final selectedCamera = _availableCameras.firstWhere(
      (c) => c.lensDirection == targetDirection,
      orElse: () => _availableCameras.first,
    );

    // The QR scanner may still be releasing the camera, so try a few times before giving up
    for (var attempt = 0; attempt < 4; attempt++) {
      final old = _cameraController;
      _cameraController = null;
      if (old != null) {
        try {
          await old.dispose();
        } catch (_) {}
      }
      await Future.delayed(Duration(milliseconds: attempt == 0 ? 400 : 700));
      if (!mounted) return;

      final controller = CameraController(
        selectedCamera,
        ResolutionPreset.medium,
        enableAudio: false,
      );
      try {
        await controller.initialize();
        if (!mounted) {
          await controller.dispose();
          return;
        }
        setState(() {
          _cameraController = controller;
          _cameraError = null;
        });
        return;
      } catch (e) {
        debugPrint('Camera start attempt ${attempt + 1} failed: $e');
        try {
          await controller.dispose();
        } catch (_) {}
      }
    }
    if (mounted) {
      setState(() => _cameraError =
          'The camera could not start. Allow camera access, close other apps that use the camera, then tap Try again.');
    }
  }

  void _showSnack(String text, Color color, {int seconds = 4}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(text),
        backgroundColor: color,
        duration: Duration(seconds: seconds),
      ),
    );
  }

  Future<String?> _processAndStampImage(XFile photoFile, String stepLabel) async {
    final bytes = await photoFile.readAsBytes();
    final p = _guardPosition;
    final out = await stampPhoto(bytes, [
      'RAKSHAK  |  $stepLabel',
      if (_guardName.isNotEmpty || _industry.isNotEmpty) '$_guardName  |  $_industry',
      if ((widget.checkpointName ?? '').isNotEmpty) 'Checkpoint: ${widget.checkpointName}',
      p != null
          ? 'GPS ${p.latitude.toStringAsFixed(6)}, ${p.longitude.toStringAsFixed(6)}  (accuracy ${p.accuracy.round()} m)'
          : 'GPS unavailable',
      stampTime(DateTime.now()),
    ]);
    return 'data:image/jpeg;base64,${base64Encode(out)}';
  }

  Future<void> _captureAndSubmit() async {
    if (_cameraController == null ||
        !_cameraController!.value.isInitialized ||
        _isSubmitting) {
      return;
    }

    setState(() => _isSubmitting = true);

    try {
      final XFile photo = await _cameraController!.takePicture();

      if (_currentStep == 1) {
        // Step 1: Process Guard Selfie
        final selfieString = await _processAndStampImage(photo, 'Guard Selfie');
        if (selfieString == null) throw Exception('Failed to process selfie.');

        _selfieBase64 = selfieString;

        // Refresh live GPS position before taking location proof
        try {
          _guardPosition = await Geolocator.getCurrentPosition(
            desiredAccuracy: LocationAccuracy.high,
          );
        } catch (_) {}

        _showSnack(
          'Step 1/2 complete. Switching to rear camera for Checkpoint Proof...',
          Colors.blueAccent,
          seconds: 2,
        );

        // Switch to Step 2
        setState(() {
          _currentStep = 2;
          _isSubmitting = false;
        });

        await _setupCameraForStep(2);
        return;
      }

      // Step 2: Process Location Proof and Submit
      final locationString =
          await _processAndStampImage(photo, 'Checkpoint Proof');
      if (locationString == null) {
        throw Exception('Failed to process checkpoint photo.');
      }
      _locationBase64 = locationString;

      final Duration uptime = SystemClock.uptime();
      final prefs = await SharedPreferences.getInstance();
      final token =
          await TokenStore.read();
      final clientScanId = const Uuid().v4();

      // Never invent the guard's position: without a real GPS fix the scan cannot be proven, so it is not sent.
      var guardPos = _guardPosition;
      if (guardPos == null) {
        try {
          guardPos = await Geolocator.getCurrentPosition(
            desiredAccuracy: LocationAccuracy.high,
            timeLimit: const Duration(seconds: 8),
          );
          _guardPosition = guardPos;
        } catch (_) {}
      }
      if (guardPos == null) {
        _showSnack('Location is not available. Turn on GPS, wait a few seconds and try again.', Colors.red, seconds: 5);
        return;
      }

      // Never invent the guard's position: without a real GPS fix the scan cannot be proven, so it is not sent.
      var guardPos = _guardPosition;
      if (guardPos == null) {
        try {
          guardPos = await Geolocator.getCurrentPosition(
            desiredAccuracy: LocationAccuracy.high,
            timeLimit: const Duration(seconds: 8),
          );
          _guardPosition = guardPos;
        } catch (_) {}
      }
      if (guardPos == null) {
        _showSnack('Location is not available. Turn on GPS, wait a few seconds and try again.', Colors.red, seconds: 5);
        return;
      }

      // Never invent the guard's position: without a real GPS fix the scan cannot be proven, so it is not sent.
      var guardPos = _guardPosition;
      if (guardPos == null) {
        try {
          guardPos = await Geolocator.getCurrentPosition(
            desiredAccuracy: LocationAccuracy.high,
            timeLimit: const Duration(seconds: 8),
          );
          _guardPosition = guardPos;
        } catch (_) {}
      }
      if (guardPos == null) {
        _showSnack('Location is not available. Turn on GPS, wait a few seconds and try again.', Colors.red, seconds: 5);
        return;
      }

      final payload = <String, dynamic>{
        'client_scan_id': clientScanId,
        'checkpoint_id': widget.checkpointId,
        'qr_lat': widget.expectedLat.toString(),
        'qr_lng': widget.expectedLng.toString(),
        'signature': widget.signature,
        'guard_lat': guardPos.latitude,
        'guard_lng': guardPos.longitude,
        'uptime_seconds': uptime.inSeconds,
        'selfie_url': _selfieBase64,
        'location_photo_url': _locationBase64,
        'photo_url': _locationBase64 ?? _selfieBase64,
      };

      final outcome = await ApiClient.postJson(
        ApiConfig.scansUrl,
        token: token,
        body: payload,
        timeout: const Duration(seconds: 20),
      );

      // Successfully logged online -> return true so the next stop unlocks immediately
      if (outcome.ok && outcome.json?['success'] == true) {
        if (!mounted) return;
        Navigator.pop(context, true);
        return;
      }

      debugPrint('Scan upload failed: ${outcome.failure} ${outcome.describe}');

      if (outcome.shouldQueue) {
        await LocalDbService().queueScan(clientScanId, payload);
        SyncService().initialize();

        final reason = outcome.failure == ApiFailure.network
            ? 'No connection'
            : outcome.failure == ApiFailure.unauthorized
                ? 'Session expired - log in again'
                : 'Server problem (${outcome.describe})';

        _showSnack(
          '$reason: scan saved offline. Both photos will sync automatically.',
          Colors.orange.shade800,
          seconds: 5,
        );
        if (!mounted) return;
        // Queued offline -> return true so guard patrol can continue offline
        Navigator.pop(context, true);
        return;
      }

      final rejectReason = outcome.message.isNotEmpty
          ? outcome.describe
          : (outcome.json?['message']?.toString() ?? 'Server rejected the scan');
      _showSnack('Scan rejected: $rejectReason', Colors.red.shade700, seconds: 8);
    } catch (e) {
      _showSnack('Error processing scan: $e', Colors.red);
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  @override
  void dispose() {
    _cameraController?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_isInitializing) {
      return const Scaffold(
        backgroundColor: Colors.black,
        body: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              CircularProgressIndicator(color: Colors.blueAccent),
              SizedBox(height: 16),
              Text('Acquiring GPS Lock & Camera...',
                  style: TextStyle(color: Colors.white)),
            ],
          ),
        ),
      );
    }

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: Text(
          _currentStep == 1
              ? 'Step 1/2: Guard Selfie'
              : 'Step 2/2: Checkpoint Proof',
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
        ),
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
      ),
      body: Column(
        children: [
          // Step progress indicator bar
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            color: Colors.grey.shade900,
            child: Row(
              children: [
                Expanded(
                  child: Container(
                    height: 4,
                    decoration: BoxDecoration(
                      color: Colors.blueAccent,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Container(
                    height: 4,
                    decoration: BoxDecoration(
                      color: _currentStep == 2
                          ? Colors.greenAccent
                          : Colors.grey.shade700,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: Container(
              width: double.infinity,
              color: Colors.black,
              child: (_cameraController != null &&
                      _cameraController!.value.isInitialized)
                  ? CameraPreview(_cameraController!)
                  : Center(
                      child: _cameraError == null
                          ? const Text('Initializing Camera...',
                              style: TextStyle(color: Colors.white54))
                          : Padding(
                              padding: const EdgeInsets.all(24),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(Icons.camera_alt_outlined,
                                      color: Colors.amber, size: 54),
                                  const SizedBox(height: 12),
                                  Text(_cameraError!,
                                      textAlign: TextAlign.center,
                                      style: const TextStyle(color: Colors.white)),
                                  const SizedBox(height: 16),
                                  ElevatedButton.icon(
                                    onPressed: () => _setupCameraForStep(_currentStep),
                                    icon: const Icon(Icons.refresh),
                                    label: const Text('Try again'),
                                  ),
                                ],
                              ),
                            ),
                    ),
            ),
          ),
          Container(
            padding: const EdgeInsets.all(24.0),
            decoration: const BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text('Live GPS Lock:',
                        style: TextStyle(
                            color: Colors.black54, fontWeight: FontWeight.w600)),
                    Text(
                      _guardPosition != null
                          ? '${_guardPosition!.latitude.toStringAsFixed(5)}, ${_guardPosition!.longitude.toStringAsFixed(5)}'
                          : 'Searching...',
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        color: _guardPosition != null
                            ? Colors.green.shade700
                            : Colors.red,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  _currentStep == 1
                      ? 'Action: Capture clear photo of your face (Front Camera)'
                      : 'Action: Capture the checkpoint tag or location (Rear Camera)',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: _currentStep == 1
                        ? Colors.blue.shade800
                        : Colors.green.shade800,
                  ),
                ),
                const SizedBox(height: 20),
                ElevatedButton.icon(
                  onPressed: _isSubmitting ? null : _captureAndSubmit,
                  style: ElevatedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    backgroundColor: _currentStep == 1
                        ? const Color(0xFF1E3A8A)
                        : const Color(0xFF15803D),
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12)),
                  ),
                  icon: _isSubmitting
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(
                              color: Colors.white, strokeWidth: 2))
                      : Icon(_currentStep == 1
                          ? Icons.camera_front
                          : Icons.camera_alt),
                  label: Text(_isSubmitting
                      ? (_currentStep == 1
                          ? 'Processing Selfie...'
                          : 'Submitting Verification...')
                      : (_currentStep == 1
                          ? 'Capture Guard Selfie (1/2)'
                          : 'Capture Checkpoint Proof (2/2)')),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}