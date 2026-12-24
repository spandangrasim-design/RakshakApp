import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

// IDENTICAL file in both apps.

/// Back camera light. [auto] fires the flash only when it is dark, [on] keeps the light on so the guard
/// can also see the place before taking the photo.
enum LightMode { auto, on, off }

/// The guard's choice, remembered until the app is closed so it is not needed again at every stop.
class CameraLight {
  static LightMode mode = LightMode.auto;
  static bool selfieLight = false;

  /// Call after the camera has started and after every change. A phone without a flash must still be able
  /// to take photos, so errors are ignored.
  static Future<void> apply(CameraController c) async {
    try {
      // The plugin can still remember the light of a camera that was closed, so always reset it first.
      await c.setFlashMode(FlashMode.off);
      if (_isFront(c) || mode == LightMode.off) return;
      await c.setFlashMode(mode == LightMode.on ? FlashMode.torch : FlashMode.auto);
    } catch (e) {
      debugPrint('Camera light not available: $e');
    }
  }
}

bool _isFront(CameraController c) => c.description.lensDirection == CameraLensDirection.front;

/// Back camera: Auto -> On -> Off. Front camera: phones have no front flash, so it turns the screen light on or off.
class CameraLightButton extends StatefulWidget {
  final CameraController controller;
  final VoidCallback onChanged;

  const CameraLightButton({super.key, required this.controller, required this.onChanged});

  @override
  State<CameraLightButton> createState() => _CameraLightButtonState();
}

class _CameraLightButtonState extends State<CameraLightButton> {
  bool _busy = false;

  Future<void> _tap() async {
    if (_busy) return;
    if (_isFront(widget.controller)) {
      CameraLight.selfieLight = !CameraLight.selfieLight;
    } else {
      CameraLight.mode = LightMode.values[(CameraLight.mode.index + 1) % LightMode.values.length];
      _busy = true;
      await CameraLight.apply(widget.controller);
      _busy = false;
    }
    if (mounted) widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final IconData icon;
    final String label;
    final bool lit;
    if (_isFront(widget.controller)) {
      lit = CameraLight.selfieLight;
      icon = lit ? Icons.lightbulb : Icons.lightbulb_outline;
      label = lit ? 'Light on' : 'Light off';
    } else {
      lit = CameraLight.mode == LightMode.on;
      switch (CameraLight.mode) {
        case LightMode.auto:
          icon = Icons.flash_auto;
          label = 'Auto';
          break;
        case LightMode.on:
          icon = Icons.flash_on;
          label = 'Light on';
          break;
        case LightMode.off:
          icon = Icons.flash_off;
          label = 'Light off';
          break;
      }
    }
    return LightPill(icon: icon, label: label, lit: lit, onTap: _tap);
  }
}

/// Shared look for the camera and QR scanner light buttons.
class LightPill extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool lit;
  final VoidCallback onTap;

  const LightPill({super.key, required this.icon, required this.label, required this.lit, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final color = lit ? Colors.black : Colors.white;
    return Material(
      color: lit ? Colors.amber : Colors.black54,
      borderRadius: BorderRadius.circular(24),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(24),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, color: color, size: 22),
              const SizedBox(width: 6),
              Text(label, style: TextStyle(color: color, fontSize: 13, fontWeight: FontWeight.w700)),
            ],
          ),
        ),
      ),
    );
  }
}

/// The camera preview with its light button on top.
class LitCameraPreview extends StatefulWidget {
  final CameraController controller;

  const LitCameraPreview({super.key, required this.controller});

  @override
  State<LitCameraPreview> createState() => _LitCameraPreviewState();
}

class _LitCameraPreviewState extends State<LitCameraPreview> {
  @override
  Widget build(BuildContext context) {
    final selfieLight = _isFront(widget.controller) && CameraLight.selfieLight;
    return Stack(
      fit: StackFit.expand,
      children: [
        if (selfieLight) const _ScreenLight(),
        Padding(
          padding: EdgeInsets.all(selfieLight ? 44 : 0),
          child: Center(child: CameraPreview(widget.controller)),
        ),
        Positioned(
          top: 12,
          right: 12,
          child: CameraLightButton(
            controller: widget.controller,
            onChanged: () => setState(() {}),
          ),
        ),
      ],
    );
  }
}

/// White screen at full brightness while visible; the phone's own brightness returns when it is removed.
class _ScreenLight extends StatefulWidget {
  const _ScreenLight();

  @override
  State<_ScreenLight> createState() => _ScreenLightState();
}

class _ScreenLightState extends State<_ScreenLight> {
  static const _channel = MethodChannel('rakshak/screen_light');

  @override
  void initState() {
    super.initState();
    _setBright(true);
  }

  @override
  void dispose() {
    _setBright(false);
    super.dispose();
  }

  Future<void> _setBright(bool on) async {
    try {
      await _channel.invokeMethod<void>('setBright', on);
    } catch (e) {
      debugPrint('Screen brightness not changed: $e'); // the white frame still gives light
    }
  }

  @override
  Widget build(BuildContext context) => const ColoredBox(color: Colors.white);
}
