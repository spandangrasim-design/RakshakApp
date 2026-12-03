import 'package:flutter/material.dart';

import '../offline/scan_queue.dart';
import '../theme/app_theme.dart';

/// Orange bar: scans saved on the phone that are still waiting for internet. Red bar: scans the server rejected.
/// Disappears by itself once everything is uploaded. Tap: retry now (orange) / see the reason (red).
class QueueBanner extends StatelessWidget {
  const QueueBanner({super.key});

  void _showFailed(BuildContext context) {
    final q = ScanQueue.instance;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('These scans were not accepted', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
              const SizedBox(height: 10),
              for (final s in q.failedItems)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Text('${s.checkpointName.isEmpty ? 'Checkpoint' : s.checkpointName}: ${s.error}', style: const TextStyle(fontSize: 15)),
                ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                      onPressed: () async {
                        Navigator.pop(ctx);
                        await q.discardFailed();
                      },
                      child: const Text('Discard'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton(
                      style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                      onPressed: () {
                        Navigator.pop(ctx);
                        q.retryFailed();
                      },
                      child: const Text('Try again'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final q = ScanQueue.instance;
    return ListenableBuilder(
      listenable: Listenable.merge([q.pending, q.failed]),
      builder: (context, _) {
        final p = q.pending.value;
        final f = q.failed.value;
        if (p == 0 && f == 0) return const SizedBox.shrink();
        final bad = f > 0;
        return Material(
          color: bad ? AppColors.danger : AppColors.warnDark,
          child: InkWell(
            onTap: () => bad ? _showFailed(context) : q.flush(),
            child: Container(
              width: double.infinity,
              constraints: const BoxConstraints(minHeight: 56),
              padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 16),
              child: Row(
                children: [
                  Icon(bad ? Icons.error_outline : Icons.cloud_upload_outlined, color: Colors.white, size: 24),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          bad ? '$f scan${f > 1 ? 's' : ''} not accepted' : '$p scan${p > 1 ? 's' : ''} waiting to upload',
                          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 16),
                        ),
                        Text(
                          bad ? 'Tap to see why' : 'Saved on this phone. Uploads when you are online. Tap to retry now.',
                          style: const TextStyle(color: Colors.white70, fontSize: 13),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
