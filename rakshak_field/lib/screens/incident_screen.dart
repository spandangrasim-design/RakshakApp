import '../widgets/incident_gps_card.dart';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:uuid/uuid.dart';

import '../api.dart';
import '../session.dart';
import '../theme/app_theme.dart';
import 'package:latlong2/latlong.dart'; // PHASE20_PIN
import '../geofence/geofence_core.dart';
import 'map_pin_screen.dart';
import 'camera_capture_screen.dart';

/// Shows only the fields this guard is allowed to fill, numbered 1..n with no gaps.
class IncidentScreen extends StatefulWidget {
  final String? checkpointName;

  const IncidentScreen({super.key, this.checkpointName});

  @override
  State<IncidentScreen> createState() => _IncidentScreenState();
}

class _IncidentScreenState extends State<IncidentScreen> {
  final _title = TextEditingController();
  final _desc = TextEditingController();
  final _location = TextEditingController();
  late String _plantName = Api.plants.isNotEmpty ? Api.plants.first : '';
  String _category = 'Security / Patrol';
  final List<Uint8List> _photos = [];
  LatLng? _pin; // PHASE20_PIN: location chosen on the map for gallery-only incidents
  final List<String> _photoSources = []; // PHASE20_GALLERY: 'camera' or 'gallery', same order as _photos
  bool _sending = false;
  final _gps = IncidentGpsController();

  late final List<String> _fields =
      Session.formFields.where((f) => f != 'group' && f != 'severity').toList();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _gps.refresh();
    });
    Api.loadIncidentCategories().then((_) {
      if (mounted) {
        setState(() {
          if (!Api.incidentCategories.contains(_category) &&
              Api.incidentCategories.isNotEmpty) {
            _category = Api.incidentCategories.first;
          }
        });
      }
    });
  }

  @override
  void dispose() {
    _gps.dispose();
    _title.dispose();
    _desc.dispose();
    _location.dispose();
    super.dispose();
  }

  void _toast(String t) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t)));

  Future<void> _takePhoto() async {
    if (_photos.length >= 5) {
      _toast('Maximum 5 photos allowed per incident.');
      return;
    }
    final bytes = await captureImage(
      context,
      title: 'Photo ${_photos.length + 1} of the incident',
      startFront: false,
    );
    if (bytes == null || !mounted) return;
    setState(() {
      _photos.add(bytes);
      _photoSources.add('camera');
      _pin = null; // a camera photo brings the live location back
    });
  }

  // PHASE20_GALLERY: camera (live location) or gallery (no location)
  Future<void> _addPhoto() async {
    if (_photos.length >= 5) {
      _toast('Maximum 5 photos allowed per incident.');
      return;
    }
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
              subtitle: const Text('You can choose the real place on a map'),
              onTap: () => Navigator.pop(ctx, ImageSource.gallery),
            ),
          ],
        ),
      ),
    );
    if (src == ImageSource.camera) {
      await _takePhoto();
    } else if (src == ImageSource.gallery) {
      await _pickFromGallery();
    }
  }

  Future<void> _pickFromGallery() async {
    final room = 5 - _photos.length;
    try {
      final files = await ImagePicker().pickMultiImage(maxWidth: 1280, maxHeight: 1280, imageQuality: 70);
      if (files.isEmpty || !mounted) return;
      final chosen = files.take(room).toList();
      final loaded = <Uint8List>[];
      for (final f in chosen) {
        loaded.add(await f.readAsBytes());
      }
      if (!mounted) return;
      setState(() {
        for (final b in loaded) {
          _photos.add(b);
          _photoSources.add('gallery');
        }
      });
      if (files.length > room) _toast('Only 5 photos are allowed. Extra photos were ignored.');
      _toast('Gallery photo added. You can choose the real place on the map below.');
    } catch (_) {
      if (mounted) _toast('Could not open the gallery.');
    }
  }

  void _removePhoto(int index) {
    setState(() {
      _photos.removeAt(index);
      if (index < _photoSources.length) _photoSources.removeAt(index);
      if (!(_photoSources.isNotEmpty && _photoSources.every((s) => s == 'gallery'))) _pin = null;
    });
  }

  bool get _galleryOnly =>
      _fields.contains('photo') &&
      _photos.isNotEmpty &&
      _photoSources.length == _photos.length &&
      _photoSources.every((s) => s == 'gallery');

  Future<void> _pickPin() async {
    final p = await Navigator.push<LatLng>(
      context,
      MaterialPageRoute(builder: (_) => MapPinScreen(policy: GeofenceService.instance.currentPolicy)),
    );
    if (p != null && mounted) setState(() => _pin = p);
  }

  // PHASE20_POLISH: the Submit button is highlighted once there is enough to send
  bool _incidentReady() {
    final needsText = _fields.contains('title') || _fields.contains('description');
    if (!needsText) return true;
    return _title.text.trim().isNotEmpty || _desc.text.trim().isNotEmpty;
  }

  Future<void> _submit() async {
    if (_sending) return;
    final hasText =
        _fields.contains('title') || _fields.contains('description');
    if (hasText && _title.text.trim().isEmpty && _desc.text.trim().isEmpty) {
      _toast('Please describe what you saw.');
      return;
    }

    final payload = <String, dynamic>{
      'client_incident_id': const Uuid().v4(),
      'reported_at': DateTime.now().toUtc().toIso8601String(),
    };
    if (_plantName.isNotEmpty) payload['plant_name'] = _plantName;
    if (_fields.contains('category')) payload['category'] = _category;
    if (_fields.contains('title') && _title.text.trim().isNotEmpty) {
      payload['title'] = _title.text.trim();
    }
    final loc = _location.text.trim();
    final desc = _desc.text.trim();
    if (_fields.contains('description') &&
        (desc.isNotEmpty || loc.isNotEmpty)) {
      payload['description'] = loc.isNotEmpty ? '[$loc] $desc' : desc;
    }
    if (_fields.contains('photo') && _photos.isNotEmpty) {
      final encodedList = _photos
          .map((b) => 'data:image/jpeg;base64,${base64Encode(b)}')
          .toList();
      payload['photo_url'] = encodedList.first;
      payload['photo_urls'] = encodedList;
      payload['photo_sources'] = List<String>.from(_photoSources);
    }

    setState(() => _sending = true);
    try {
      payload.addAll(await _gps.forSubmission()); // the guard's live location is the default
      if (_galleryOnly && _pin != null) {
        payload['location_source'] = 'MAP_PIN'; // the server uses the pin instead of the live location
        payload['pin_latitude'] = _pin!.latitude;
        payload['pin_longitude'] = _pin!.longitude;
      }
      if (!mounted) return;
      await Api.createIncident(payload);
      if (!mounted) return;
      _toast('Incident reported.');
      Navigator.pop(context, true);
    } catch (e) {
      if (!mounted) return;
      _toast('Could not send incident: $e');
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Report Incident')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (Api.plants.isNotEmpty) ...[
            const Text('Plant / Unit',
                style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            DropdownButtonFormField<String>(
              initialValue: Api.plants.contains(_plantName)
                  ? _plantName
                  : Api.plants.first,
              items: Api.plants
                  .map((p) => DropdownMenuItem(value: p, child: Text(p)))
                  .toList(),
              onChanged: (v) => setState(() => _plantName = v ?? ''),
              decoration: const InputDecoration(border: OutlineInputBorder()),
            ),
            const SizedBox(height: 14),
          ],
          if (_fields.contains('category')) ...[
            const Text('Category',
                style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            DropdownButtonFormField<String>(
              initialValue:
                  Api.incidentCategories.contains(_category) ? _category : null,
              items: (Api.incidentCategories.isNotEmpty
                      ? Api.incidentCategories
                      : [
                          'Security / Patrol',
                          'Asset Breach',
                          'Fire / Hazard',
                          'Access Control'
                        ])
                  .map((c) => DropdownMenuItem(value: c, child: Text(c)))
                  .toList(),
              onChanged: (v) => setState(() => _category = v ?? _category),
              decoration: const InputDecoration(border: OutlineInputBorder()),
            ),
            const SizedBox(height: 14),
          ],
          if (_fields.contains('title')) ...[
            const Text('Title', style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            TextField(
              controller: _title,
              decoration: const InputDecoration(
                hintText: 'Short summary of incident',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 14),
          ],
          if (_fields.contains('description')) ...[
            const Text('Location & Details',
                style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            TextField(
              controller: _location,
              decoration: InputDecoration(
                hintText: widget.checkpointName != null
                    ? 'Near ${widget.checkpointName}'
                    : 'Checkpoint or area name',
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _desc,
              maxLines: 4,
              decoration: const InputDecoration(
                hintText: 'Describe what happened...',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 14),
          ],
          if (_fields.contains('photo')) ...[
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'Evidence Photos (${_photos.length}/5)',
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ],
            ),
            const SizedBox(height: 6),
            if (_photos.isEmpty)
              OutlinedButton.icon(
                onPressed: _sending ? null : _addPhoto,
                icon: const Icon(Icons.add_a_photo_outlined),
                label: const Text('Add Incident Photo (Up to 5)'),
                style: OutlinedButton.styleFrom(
                    minimumSize: const Size.fromHeight(48)),
              )
            else
              SizedBox(
                height: 108,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: _photos.length + (_photos.length < 5 ? 1 : 0),
                  separatorBuilder: (_, __) => const SizedBox(width: 8),
                  itemBuilder: (context, idx) {
                    if (idx == _photos.length) {
                      return InkWell(
                        onTap: _sending ? null : _addPhoto,
                        child: Container(
                          width: 96,
                          decoration: BoxDecoration(
                            border: Border.all(color: Colors.grey.shade400),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: const Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(Icons.add_a_photo_outlined),
                              SizedBox(height: 4),
                              Text('Add Photo', style: TextStyle(fontSize: 12)),
                            ],
                          ),
                        ),
                      );
                    }
                    return Stack(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: Image.memory(
                            _photos[idx],
                            width: 108,
                            height: 108,
                            fit: BoxFit.cover,
                          ),
                        ),
                        Positioned(
                          top: 4,
                          right: 4,
                          child: InkWell(
                            onTap: _sending ? null : () => _removePhoto(idx),
                            child: Container(
                              padding: const EdgeInsets.all(4),
                              decoration: const BoxDecoration(
                                color: Colors.black87,
                                shape: BoxShape.circle,
                              ),
                              child: const Icon(Icons.close,
                                  size: 14, color: Colors.white),
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
            const SizedBox(height: 18),
          ],
          if (_galleryOnly) ...[
            GalleryPinCard(pin: _pin, onPick: _pickPin, onClear: () => setState(() => _pin = null)),
            const SizedBox(height: 12),
          ],
          IncidentGpsCard(controller: _gps, locked: _sending),
          const SizedBox(height: 16),
          AnimatedBuilder(
            animation: Listenable.merge([_title, _desc]),
            builder: (context, _) {
              final ready = !_sending && _incidentReady();
              return ElevatedButton(
                onPressed: _sending ? null : _submit,
                style: ElevatedButton.styleFrom(
                  minimumSize: const Size.fromHeight(48),
                  backgroundColor: ready ? AppColors.brand : AppColors.line,
                  foregroundColor: ready ? Colors.white : AppColors.inkSoft,
                  disabledBackgroundColor: AppColors.line,
                  disabledForegroundColor: AppColors.inkSoft,
                  elevation: ready ? 2 : 0,
                ),
                child: Text(_sending ? 'Submitting...' : 'Submit Incident Report'),
              );
            },
          ),
        ],
      ),
    );
  }
}
