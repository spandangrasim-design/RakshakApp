import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import '../services/incident_service.dart';
import '../theme/app_theme.dart';

class IncidentThreadScreen extends StatefulWidget {
  final String incidentId;
  final String token;
  final String guardName;

  const IncidentThreadScreen({
    super.key,
    required this.incidentId,
    required this.token,
    required this.guardName,
  });

  @override
  State<IncidentThreadScreen> createState() => _IncidentThreadScreenState();
}

class _IncidentThreadScreenState extends State<IncidentThreadScreen> {
  Map<String, dynamic>? incident;
  List<dynamic> updates = [];
  bool isLoading = true;
  bool isPosting = false;

  final TextEditingController _messageController = TextEditingController();
  File? _selectedImage;
  final ImagePicker _picker = ImagePicker();

  @override
  void initState() {
    super.initState();
    _loadThread();
  }

  Future<void> _loadThread() async {
    try {
      final data = await IncidentService.fetchIncidentDetails(widget.incidentId, widget.token);
      if (mounted) {
        setState(() {
          incident = data['incident'];
          updates = data['updates'] ?? [];
          isLoading = false;
        });
      }
    } catch (e) {
      debugPrint('Error loading incident thread: $e');
      if (mounted) setState(() => isLoading = false);
    }
  }

  Future<void> _pickImage() async {
    // PHASE20_GALLERY: camera or gallery
    final src = await showModalBottomSheet<ImageSource>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.camera_alt_outlined),
              title: const Text('Take photo now'),
              subtitle: const Text('Your live location is recorded'),
              onTap: () => Navigator.pop(ctx, ImageSource.camera),
            ),
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('Choose from gallery'),
              subtitle: const Text('No location is recorded for gallery photos'),
              onTap: () => Navigator.pop(ctx, ImageSource.gallery),
            ),
          ],
        ),
      ),
    );
    if (src == null) return;
    final XFile? image = await _picker.pickImage(
      source: src,
      imageQuality: 60,
      maxWidth: 1024,
    );
    if (image != null) setState(() => _selectedImage = File(image.path));
  }

  Future<void> _sendUpdate() async {
    if (_messageController.text.trim().isEmpty && _selectedImage == null) return;

    setState(() => isPosting = true);

    String? base64Image;
    if (_selectedImage != null) {
      final bytes = await _selectedImage!.readAsBytes();
      base64Image = "data:image/jpeg;base64,${base64Encode(bytes)}";
    }

    final success = await IncidentService.postIncidentUpdate(
      incidentId: widget.incidentId,
      token: widget.token,
      guardName: widget.guardName,
      message: _messageController.text.trim(),
      base64Photo: base64Image,
    );

    if (success) {
      _messageController.clear();
      setState(() => _selectedImage = null);
      await _loadThread();
    }
    setState(() => isPosting = false);
  }

  /// Converts any image URL (legacy pub-*.r2.dev, full URL, or relative key) 
  /// into the authenticated Worker media streaming endpoint
  String? _resolveSecurePhotoUrl(String? rawUrl) {
    if (rawUrl == null || rawUrl.trim().isEmpty || rawUrl == 'null') {
      return null;
    }
    final trimmed = rawUrl.trim();
    if (trimmed.startsWith('data:image/')) {
      return trimmed;
    }

    const workerMediaBase = 'https://rakshak-api.spandangrasim.workers.dev/api/v1/media';

    // Case 1: Legacy public R2 dev URL
    if (trimmed.contains('.r2.dev/')) {
      final fileKey = trimmed.split('.r2.dev/').last;
      return '$workerMediaBase/$fileKey';
    }

    // Case 2: Already an authenticated Worker URL
    if (trimmed.contains('/api/v1/media/')) {
      return trimmed.split('?').first;
    }

    // Case 3: Other external HTTP/HTTPS URL
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return trimmed;
    }

    // Case 4: Relative key (e.g., incidents/abc.jpg)
    final cleanKey = trimmed.replaceFirst(RegExp(r'^/+'), '');
    return '$workerMediaBase/$cleanKey';
  }

  void _showEnlargedPhoto(String secureUrl) {
    final isBase64 = secureUrl.startsWith('data:image/');

    showDialog(
      context: context,
      builder: (_) => Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.all(12),
        child: Stack(
          alignment: Alignment.topRight,
          children: [
            InteractiveViewer(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: isBase64
                    ? Image.memory(
                        base64Decode(secureUrl.split(',').last),
                        fit: BoxFit.contain,
                        errorBuilder: (_, __, ___) => _errorContainer(),
                      )
                    : Image.network(
                        secureUrl,
                        headers: {'Authorization': 'Bearer ${widget.token}'},
                        fit: BoxFit.contain,
                        loadingBuilder: (context, child, progress) {
                          if (progress == null) return child;
                          return Container(
                            height: 250,
                            color: Colors.black26,
                            child: const Center(
                              child: CircularProgressIndicator(color: Colors.white),
                            ),
                          );
                        },
                        errorBuilder: (_, __, ___) => _errorContainer(),
                      ),
              ),
            ),
            IconButton(
              icon: const Icon(Icons.close, color: Colors.white, size: 30),
              onPressed: () => Navigator.pop(context),
            ),
          ],
        ),
      ),
    );
  }

  Widget _errorContainer() {
    return Container(
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
      ),
      child: const Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.lock_outline, color: AppColors.danger),
          SizedBox(width: 8),
          Text(
            "Unable to load full-size protected photo.",
            style: TextStyle(color: Colors.black87, fontSize: 13),
          ),
        ],
      ),
    );
  }

  Widget _buildNetworkImage(String? rawPhotoUrl) {
    final secureUrl = _resolveSecurePhotoUrl(rawPhotoUrl);
    if (secureUrl == null) {
      return const SizedBox.shrink();
    }

    final isBase64 = secureUrl.startsWith('data:image/');

    return GestureDetector(
      onTap: () => _showEnlargedPhoto(secureUrl),
      child: Padding(
        padding: const EdgeInsets.only(top: 8.0),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: isBase64
              ? Image.memory(
                  base64Decode(secureUrl.split(',').last),
                  height: 160,
                  width: double.infinity,
                  fit: BoxFit.cover,
                )
              : Image.network(
                  secureUrl,
                  headers: {'Authorization': 'Bearer ${widget.token}'},
                  height: 160,
                  width: double.infinity,
                  fit: BoxFit.cover,
                  loadingBuilder: (context, child, progress) {
                    if (progress == null) return child;
                    return Container(
                      height: 160,
                      color: AppColors.surfaceAlt,
                      child: const Center(
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    );
                  },
                  errorBuilder: (context, error, stackTrace) {
                    return Container(
                      height: 80,
                      decoration: BoxDecoration(
                        color: AppColors.surfaceAlt,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: AppColors.lineStrong),
                      ),
                      alignment: Alignment.center,
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(Icons.lock_outline, color: AppColors.inkMute, size: 18),
                          const SizedBox(width: 8),
                          Text(
                            "Protected photo evidence unavailable",
                            style: TextStyle(color: AppColors.inkSoft, fontSize: 12),
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (isLoading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (incident == null) {
      return Scaffold(
        appBar: AppBar(title: const Text("Incident Details")),
        body: const Center(child: Text("Incident record not found.")),
      );
    }

    final isResolved = (incident!['status'] ?? '').toString().toUpperCase() == 'RESOLVED';

    return Scaffold(
      backgroundColor: AppColors.surfaceAlt,
      appBar: AppBar(
        title: Text(
          incident!['title'] ?? 'Incident Thread',
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
        ),
        backgroundColor: AppColors.brandDark,
        foregroundColor: Colors.white,
      ),
      body: Column(
        children: [
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                _buildChatBubble(
                  sender: "Initial Report",
                  message: incident!['description'] ?? '',
                  photoUrl: incident!['photo_url'],
                  isMe: true,
                  timestamp: incident!['reported_at'] ?? '',
                ),
                ...updates.map((update) {
                  final isGuard = update['sender_type'] == 'GUARD' || update['sender_type'] == 'guard';
                  return _buildChatBubble(
                    sender: "${update['sender_name']} (${update['sender_type']})",
                    message: update['message'] ?? '',
                    photoUrl: update['photo_url'],
                    isMe: isGuard,
                    timestamp: update['created_at'] ?? '',
                  );
                }),
              ],
            ),
          ),
          if (!isResolved) _buildInputArea(),
          if (isResolved)
            Container(
              padding: const EdgeInsets.all(16),
              color: AppColors.okSoft,
              width: double.infinity,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.check_circle, color: AppColors.ok, size: 20),
                  const SizedBox(width: 8),
                  Text(
                    "This ticket has been marked as RESOLVED by an Admin.",
                    style: TextStyle(color: AppColors.okDark, fontWeight: FontWeight.bold),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildChatBubble({
    required String sender,
    required String message,
    String? photoUrl,
    required bool isMe,
    required String timestamp,
  }) {
    return Align(
      alignment: isMe ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: EdgeInsets.only(bottom: 14, left: isMe ? 48 : 0, right: isMe ? 0 : 48),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: isMe ? AppColors.brandSoft : Colors.white,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: isMe ? AppColors.brandSoft : AppColors.line,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  sender,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                    color: isMe ? AppColors.brandDark : AppColors.inkSoft,
                  ),
                ),
                Text(
                  timestamp.length >= 16 ? timestamp.substring(11, 16) : '',
                  style: TextStyle(fontSize: 12, color: AppColors.inkMute),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              message,
              style: const TextStyle(fontSize: 14, color: AppColors.ink),
            ),
            _buildNetworkImage(photoUrl),
          ],
        ),
      ),
    );
  }

  Widget _buildInputArea() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border(top: BorderSide(color: AppColors.line)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_selectedImage != null)
            Stack(
              children: [
                Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  height: 80,
                  width: 80,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(8),
                    image: DecorationImage(image: FileImage(_selectedImage!), fit: BoxFit.cover),
                  ),
                ),
                Positioned(
                  right: -8,
                  top: -8,
                  child: IconButton(
                    icon: const Icon(Icons.cancel, color: AppColors.danger),
                    onPressed: () => setState(() => _selectedImage = null),
                  ),
                )
              ],
            ),
          Row(
            children: [
              IconButton(
                icon: const Icon(Icons.camera_alt, color: AppColors.brandDark),
                onPressed: _pickImage,
              ),
              Expanded(
                child: TextField(
                  controller: _messageController,
                  decoration: InputDecoration(
                    hintText: "Add comment or update...",
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(20),
                      borderSide: BorderSide.none,
                    ),
                    filled: true,
                    fillColor: AppColors.surfaceAlt,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  ),
                  maxLines: null,
                ),
              ),
              const SizedBox(width: 8),
              isPosting
                  ? const SizedBox(
                      width: 28,
                      height: 28,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : CircleAvatar(
                      backgroundColor: AppColors.brandDark,
                      radius: 20,
                      child: IconButton(
                        icon: const Icon(Icons.send, color: Colors.white, size: 18),
                        onPressed: _sendUpdate,
                      ),
                    ),
            ],
          ),
        ],
      ),
    );
  }
}