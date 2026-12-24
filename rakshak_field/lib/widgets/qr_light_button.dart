import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../media/camera_light.dart';

/// Turns the phone light on or off while scanning a QR code. Hidden on phones without a flash.
class QrLightButton extends StatelessWidget {
  final MobileScannerController controller;

  const QrLightButton({super.key, required this.controller});

  Future<void> _toggle() async {
    try {
      await controller.toggleTorch();
    } catch (e) {
      debugPrint('QR light not available: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<MobileScannerState>(
      valueListenable: controller,
      builder: (context, state, _) {
        if (!state.isRunning || state.torchState == TorchState.unavailable) return const SizedBox.shrink();
        final lit = state.torchState == TorchState.on;
        return LightPill(
          icon: lit ? Icons.flashlight_on : Icons.flashlight_off,
          label: lit ? 'Light on' : 'Light off',
          lit: lit,
          onTap: _toggle,
        );
      },
    );
  }
}
