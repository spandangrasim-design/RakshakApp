import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../theme/app_theme.dart';

/// Full-screen confirmation after a verified scan: green tick, checkpoint, time, and a short buzz.
/// Closes by itself after about 2 seconds; tapping anywhere closes it sooner.
Future<void> showScanSuccess(BuildContext context, {required String name, Uint8List? photo, bool savedOffline = false}) async {
  try {
    HapticFeedback.heavyImpact();
  } catch (_) {}
  await showDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierColor: Colors.black87,
    builder: (_) => _ScanSuccess(name: name, photo: photo, savedOffline: savedOffline),
  );
}

class _ScanSuccess extends StatefulWidget {
  final String name;
  final Uint8List? photo;
  final bool savedOffline;
  const _ScanSuccess({required this.name, this.photo, this.savedOffline = false});

  @override
  State<_ScanSuccess> createState() => _ScanSuccessState();
}

class _ScanSuccessState extends State<_ScanSuccess> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(const Duration(milliseconds: 2200), () {
      if (mounted && Navigator.of(context).canPop()) Navigator.of(context).pop();
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  String _time() {
    final t = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(t.hour)}:${two(t.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: () => Navigator.of(context).pop(),
      child: Dialog(
        backgroundColor: Colors.white,
        insetPadding: const EdgeInsets.symmetric(horizontal: 28),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 28, 24, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircleAvatar(radius: 38, backgroundColor: AppColors.okSoft, child: Icon(Icons.check_rounded, size: 52, color: AppColors.okDark)),
              const SizedBox(height: 16),
              Text(widget.savedOffline ? 'Saved on this phone' : 'Checkpoint verified', style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
              const SizedBox(height: 6),
              Text(widget.name, textAlign: TextAlign.center, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
              const SizedBox(height: 4),
              Text(widget.savedOffline ? 'No internet - it uploads by itself later' : 'Recorded at ${_time()}', textAlign: TextAlign.center, style: const TextStyle(fontSize: 14, color: Colors.black54)),
              if (widget.photo != null) ...[
                const SizedBox(height: 14),
                ClipRRect(borderRadius: BorderRadius.circular(12), child: Image.memory(widget.photo!, height: 120, fit: BoxFit.cover)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
