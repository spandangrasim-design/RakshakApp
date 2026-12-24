import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../media/camera_light.dart';
import '../media/photo_cleanup.dart';
import '../media/photo_stamp.dart';

/// Opens the in-app camera and returns the JPEG bytes, or null if cancelled.
/// When [lockLens] is true, the camera switch button is hidden and the user
/// is restricted strictly to front (selfie) or back (site photo).
Future<Uint8List?> captureImage(
  BuildContext context, {
  required String title,
  required bool startFront,
  bool lockLens = true,
}) {
  return Navigator.of(context).push<Uint8List>(
    MaterialPageRoute(
      builder: (_) => CameraCaptureScreen(
        title: title,
        startFront: startFront,
        lockLens: lockLens,
      ),
    ),
  );
}

class CameraCaptureScreen extends StatefulWidget {
  final String title;
  final bool startFront;
  final bool lockLens;

  const CameraCaptureScreen({
    super.key,
    required this.title,
    required this.startFront,
    this.lockLens = true,
  });

  @override
  State<CameraCaptureScreen> createState() => _CameraCaptureScreenState();
}

class _CameraCaptureScreenState extends State<CameraCaptureScreen> with WidgetsBindingObserver {
  List<CameraDescription> _cameras = [];
  CameraController? _controller;
  late CameraLensDirection _lens;

  bool _opening = true;
  bool _capturing = false;
  String? _error;
  Uint8List? _shot;

  @override
  void initState() {
    super.initState();
    _lens = widget.startFront ? CameraLensDirection.front : CameraLensDirection.back;
    WidgetsBinding.instance.addObserver(this);
    _init();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    final c = _controller;
    _controller = null;
    c?.dispose();
    super.dispose();
  }

  Future<void> _init() async {
    setState(() {
      _opening = true;
      _error = null;
    });
    // Allow any previous CameraX session (e.g. Step 1 selfie or QR scanner) to finish releasing hardware
    await Future.delayed(const Duration(milliseconds: 350));
    if (!mounted) return;

    try {
      _cameras = await availableCameras();
      if (_cameras.isEmpty) throw Exception('No camera found');
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _error = 'No camera was found on this phone.';
        _opening = false;
      });
      return;
    }

    if (widget.lockLens && !_cameras.any((c) => c.lensDirection == _lens)) {
      if (!mounted) return;
      setState(() {
        _error = widget.startFront
            ? 'Front camera is required for selfie verification but was not found.'
            : 'Back camera is required for site photo verification but was not found.';
        _opening = false;
      });
      return;
    }

    await _openWithRetry(_lens);
  }

  Future<bool> _openWithRetry(CameraLensDirection lens) async {
    for (var attempt = 0; attempt < 4; attempt++) {
      if (!mounted) return false;
      if (await _open(lens)) return true;
      await Future.delayed(const Duration(milliseconds: 700));
    }
    if (!mounted) return false;
    setState(() {
      _error = 'The camera could not start. Allow camera access and close other apps using it.';
      _opening = false;
    });
    return false;
  }

  /// Returns true when the preview is running.
  Future<bool> _open(CameraLensDirection lens) async {
    if (!mounted) return false;
    setState(() {
      _opening = true;
      _error = null;
    });

    final old = _controller;
    _controller = null;
    if (old != null) {
      try {
        await old.dispose();
      } catch (_) {}
      await Future.delayed(const Duration(milliseconds: 200));
    }

    CameraController? controller;
    try {
      final matching = _cameras.where((c) => c.lensDirection == lens).toList();
      if (widget.lockLens && matching.isEmpty) {
        return false;
      }
      final description = matching.isNotEmpty ? matching.first : _cameras.first;

      controller = CameraController(
        description,
        ResolutionPreset.high,
        enableAudio: false,
      );
      await controller.initialize();
      await CameraLight.apply(controller);
      if (!mounted) {
        await controller.dispose();
        return true;
      }
      setState(() {
        _controller = controller;
        _lens = description.lensDirection;
        _opening = false;
      });
      return true;
    } catch (_) {
      try {
        await controller?.dispose();
      } catch (_) {}
      return false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_opening) return;
    final c = _controller;
    if (state == AppLifecycleState.inactive) {
      if (c != null) {
        _controller = null;
        c.dispose();
        if (mounted) setState(() {});
      }
    } else if (state == AppLifecycleState.resumed && _controller == null && _shot == null && _cameras.isNotEmpty) {
      _openWithRetry(_lens);
    }
  }

  bool get _canSwitch =>
      !widget.lockLens &&
      _cameras.any((c) => c.lensDirection == CameraLensDirection.front) &&
      _cameras.any((c) => c.lensDirection == CameraLensDirection.back);

  Future<void> _switch() async {
    if (widget.lockLens || _opening || _capturing) return;
    await _openWithRetry(_lens == CameraLensDirection.front ? CameraLensDirection.back : CameraLensDirection.front);
  }

  Future<void> _capture() async {
    final c = _controller;
    if (c == null || !c.value.isInitialized || _capturing) return;
    setState(() => _capturing = true);
    try {
      final photo = await c.takePicture();
      final bytes = await shrinkPhoto(await readAndDeletePhoto(photo));
      _controller = null;
      try {
        await c.dispose();
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        _shot = bytes;
        _capturing = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _capturing = false);
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not take the photo. Try again.')));
    }
  }

  /// Fallback if the in-app camera fails on some phones: use the phone's own camera app.
  Future<void> _useCameraApp() async {
    try {
      final shot = await ImagePicker().pickImage(
        source: ImageSource.camera,
        preferredCameraDevice: _lens == CameraLensDirection.front ? CameraDevice.front : CameraDevice.rear,
        maxWidth: 1280,
        maxHeight: 1280,
        imageQuality: 70,
      );
      if (shot == null) return;
      final bytes = await readAndDeletePhoto(shot);
      if (!mounted) return;
      setState(() => _shot = bytes);
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not open the camera app.')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final badgeText = widget.startFront ? 'FRONT CAMERA LOCKED' : 'BACK CAMERA LOCKED';

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: Text(widget.title, style: const TextStyle(color: Colors.white, fontSize: 16)),
        backgroundColor: Colors.black,
        iconTheme: const IconThemeData(color: Colors.white),
      ),
      body: SafeArea(
        child: Column(
          children: [
            if (widget.lockLens)
              Container(
                width: double.infinity,
                color: Colors.white10,
                padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 12),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      widget.startFront ? Icons.face : Icons.photo_camera_back,
                      size: 14,
                      color: Colors.amberAccent,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      badgeText,
                      style: const TextStyle(
                        color: Colors.amberAccent,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.6,
                      ),
                    ),
                  ],
                ),
              ),
            Expanded(child: _body()),
          ],
        ),
      ),
    );
  }

  Widget _body() {
    if (_shot != null) {
      return Column(
        children: [
          Expanded(child: Center(child: Image.memory(_shot!))),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(foregroundColor: Colors.white),
                    onPressed: () {
                      setState(() => _shot = null);
                      _openWithRetry(_lens);
                    },
                    child: const Text('Retake'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton(
                    onPressed: () => Navigator.of(context).pop(_shot),
                    child: const Text('Use this photo'),
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    }

    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.camera_alt_outlined, color: Colors.amber, size: 54),
              const SizedBox(height: 12),
              Text(_error!, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white)),
              const SizedBox(height: 20),
              ElevatedButton.icon(
                onPressed: _init,
                icon: const Icon(Icons.refresh),
                label: const Text('Try again'),
              ),
              const SizedBox(height: 8),
              TextButton(
                onPressed: _useCameraApp,
                child: const Text('Use the phone camera app instead'),
              ),
              const Text(
                'The phone camera app may keep its own copy in your gallery.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white54, fontSize: 12),
              ),
            ],
          ),
        ),
      );
    }

    final c = _controller;
    if (_opening || c == null || !c.value.isInitialized) {
      return const Center(child: CircularProgressIndicator(color: Colors.white));
    }

    return Column(
      children: [
        Expanded(
          child: LitCameraPreview(
            key: ValueKey('${_lens.name}_${c.hashCode}'),
            controller: c,
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 18, horizontal: 24),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              SizedBox(
                width: 56,
                child: _canSwitch
                    ? IconButton(
                        onPressed: _switch,
                        iconSize: 30,
                        color: Colors.white,
                        tooltip: 'Switch camera',
                        icon: const Icon(Icons.cameraswitch_outlined),
                      )
                    : null,
              ),
              GestureDetector(
                onTap: _capture,
                child: Container(
                  width: 72,
                  height: 72,
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 3)),
                  child: Container(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: _capturing ? Colors.grey : Colors.white,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 56),
            ],
          ),
        ),
      ],
    );
  }
}
