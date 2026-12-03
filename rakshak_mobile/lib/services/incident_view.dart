// PHASE12_INCIDENT_APPS: what the incident screens may show for this industry (severity / category / plant / group switches).
import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

class IncidentView {
  final bool severity;
  final bool category;
  final bool plant;
  final bool group;
  const IncidentView({this.severity = true, this.category = true, this.plant = true, this.group = false});

  static const IncidentView defaults = IncidentView();

  /// Reads what the server told this device at login / refresh. Nothing saved yet = show everything as before.
  static Future<IncidentView> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      var severity = true, category = true, plant = true, group = false;
      final rawFields = prefs.getString('incident_form_fields');
      if (rawFields != null && rawFields.isNotEmpty) {
        final fields = (jsonDecode(rawFields) as List).map((e) => e.toString()).toList();
        severity = fields.contains('severity');
        category = fields.contains('category');
      }
      final rawMods = prefs.getString('visible_modules');
      if (rawMods != null && rawMods.isNotEmpty) {
        final mods = jsonDecode(rawMods);
        if (mods is Map) {
          plant = mods['incident_plant_routing'] == true;
          group = mods['incident_groups'] == true;
        }
      }
      return IncidentView(severity: severity, category: category, plant: plant, group: group);
    } catch (_) {
      return defaults;
    }
  }

  /// "Plant 1 · Control Room", only the parts this industry uses; empty when there is nothing to show.
  String placeLabel(Map<String, dynamic> incident) {
    final parts = <String>[];
    if (plant) {
      final p = (incident['plant_name'] ?? '').toString().trim();
      if (p.isNotEmpty) parts.add(p);
    }
    if (group) {
      final g = (incident['assignment_group'] ?? '').toString().trim();
      if (g.isNotEmpty) parts.add(g);
    }
    return parts.join(' · ');
  }
}
