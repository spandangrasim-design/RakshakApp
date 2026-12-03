#!/usr/bin/env bash
# phase12_step3_incident_apps.sh
# The two apps follow the Super Admin incident switches, and assigned responders can finally see their cases.
#   * App 1 (rakshak_mobile)  incident list + Home preview: severity badge, category and plant / group only when switched ON for
#                             the industry (otherwise a neutral icon and no empty fields). Creating a ticket is unchanged.
#   * App 2 (rakshak_field)   the guest incident form shows a Plant picker only when the industry routes by plant; the fake plants
#                             "Test - P1 / Test2 - P2" are gone from the app and from the server
#   * backend/src/index.ts    an app user sees the incidents they reported AND the ones assigned to them (list, details, replies);
#                             a plant name that is not one of the industry's real plants is ignored instead of routed
# Needs phase12 step 1 + 2. No SQL. Dry run by default.
#   bash phase12_step3_incident_apps.sh            # dry run
#   bash phase12_step3_incident_apps.sh --apply
#   bash phase12_step3_incident_apps.sh --undo
set -euo pipefail
MODE="${1:-dry}"; BK="_phase0_backup/phase12_step3"
FILES="backend/src/index.ts rakshak_mobile/lib/screens/dashboard_screen.dart rakshak_mobile/lib/screens/incident_list_screen.dart rakshak_mobile/lib/widgets/home_incidents_preview.dart rakshak_mobile/lib/screens/incident_report_screen.dart rakshak_field/lib/api.dart rakshak_field/lib/screens/incident_screen.dart"
[ -d backend/src ] && [ -d rakshak_mobile/lib ] && [ -d rakshak_field/lib ] || { echo "Run this from the repo root."; exit 1; }
grep -q "PHASE12_INCIDENT_GROUPS" backend/src/index.ts || { echo "STOP: run phase12_step1_incident_groups_routing.sh first."; exit 1; }
if [ "$MODE" = "--undo" ]; then
  [ -d "$BK" ] || { echo "No backup found."; exit 1; }
  for f in $FILES; do cp "$BK/$(echo $f | tr / _)" "$f"; echo "  restored $f"; done
  rm -f rakshak_mobile/lib/services/incident_view.dart; echo "  removed incident_view.dart"; exit 0
fi
python3 - "$MODE" "$BK" <<'PY'
import sys, os
mode, bk = sys.argv[1], sys.argv[2]
MARK = "PHASE12_INCIDENT_APPS"
def finish(path, o, s, n):
    print("  [ok]   %s (%s)" % (path, n))
    if mode == "--apply":
        os.makedirs(bk, exist_ok=True)
        open(os.path.join(bk, path.replace("/", "_")), "w").write(o)
        open(path, "w").write(s)
def edit(path, ops):
    s = open(path).read()
    if MARK in s: print("  [skip] %s (already done)" % path); return
    o = s
    for label, old, new, cnt in ops:
        c = s.count(old)
        if c != cnt:
            print("  [STOP] %s: '%s' expected %d place(s), found %d. Nothing was changed." % (path, label, cnt, c)); sys.exit(2)
        s = s.replace(old, new)
    finish(path, o, s, "%d edits" % len(ops))
def newfile(path, text):
    if os.path.exists(path): print("  [skip] %s (exists)" % path); return
    print("  [ok]   %s" % path)
    if mode == "--apply":
        os.makedirs(os.path.dirname(path) or ".", exist_ok=True); open(path, "w").write(text)
VIEW_DART = r'''// PHASE12_INCIDENT_APPS: what the incident screens may show for this industry (severity / category / plant / group switches).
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
'''

# ============================ backend ============================
edit("backend/src/index.ts", [
 ("unknown plant", "    return p ? pick(p) : { id: null, name: wantName, code: null }\n",
  "    if (p) return pick(p)   // a name that is not one of this industry's plants (old app default, typo) is ignored, never routed\n", 1),
 ("field plants", "    let plants: string[] = ['Test - P1', 'Test2 - P2'];\n    try {\n      const plantRows = await ensureTenantPlants(supabase, a.tenant_id);\n      const activeNames = plantRows.filter((p: any) => p.is_active !== false).map((p: any) => p.name);\n      if (activeNames.length > 0) plants = activeNames;\n    } catch {}\n",
  "    // PHASE12_INCIDENT_APPS: only this industry's real plants, and none at all when plant routing is switched off\n    let plants: string[] = [];\n    if (incidentRouting(a).plants) {\n      try {\n        const plantRows = await ensureTenantPlants(supabase, a.tenant_id);\n        plants = plantRows.filter((p: any) => p.is_active !== false).map((p: any) => p.name);\n      } catch {}\n    }\n", 1),
 ("helper", "async function sendPlantIncidentEmail(\n",
  "// PHASE12_INCIDENT_APPS: an app user sees the incidents they reported AND the ones assigned to them\nfunction mineFilter(guardId: string, name: string): string {\n  const parts = [`guard_id.eq.${guardId}`];\n  if (name) parts.push(`assigned_to.eq.\"${name.replace(/[\\\\\"]/g, '\\\\$&')}\"`);\n  return parts.join(',');\n}\n\nasync function isMyIncident(supabase: any, a: any, inc: any): Promise<boolean> {\n  if (inc.guard_id === a.guard_id) return true;\n  const assigned = String(inc.assigned_to || '').trim().toLowerCase();\n  if (!assigned) return false;\n  const { data } = await supabase.from('guards').select('full_name').eq('tenant_id', inc.tenant_id).eq('guard_id', a.guard_id).maybeSingle();\n  return String(data?.full_name || '').trim().toLowerCase() === assigned;\n}\n\nasync function sendPlantIncidentEmail(\n", 1),
 ("seen", "    if (!incident || (c.get('auth').tier === 'USER' && incident.guard_id !== c.get('auth').guard_id)) {\n",
  "    if (!incident || (c.get('auth').tier === 'USER' && !(await isMyIncident(supabase, c.get('auth'), incident)))) {\n", 2),
 ("my name", "    const guardsList = guardsRes.data || [];\n    const guardsMap = new Map(guardsList.map((g: any) => [g.guard_id, g]));\n",
  "    const guardsList = guardsRes.data || [];\n    const guardsMap = new Map(guardsList.map((g: any) => [g.guard_id, g]));\n    const myName = a.tier === 'USER' ? String((guardsMap.get(a.guard_id) as any)?.full_name || '') : '';\n", 1),
 ("summary mine", "    if (a.tier === 'USER') summaryQuery = summaryQuery.eq('guard_id', a.guard_id);\n", "    if (a.tier === 'USER') summaryQuery = summaryQuery.or(mineFilter(a.guard_id, myName));\n", 1),
 ("list mine", "    if (a.tier === 'USER') incQuery = incQuery.eq('guard_id', a.guard_id);\n", "    if (a.tier === 'USER') incQuery = incQuery.or(mineFilter(a.guard_id, myName));\n", 1),
])

# ============================ App 1 (rakshak_mobile) ============================
newfile("rakshak_mobile/lib/services/incident_view.dart", VIEW_DART)

edit("rakshak_mobile/lib/screens/dashboard_screen.dart", [
 ("save modules", "          await prefs.setBool('is_super_admin', isSuper);\n\n          if (mounted) {\n            setState(() {\n              _perms = updated;",
  "          await prefs.setBool('is_super_admin', isSuper);\n          if (data['visible_modules'] is Map) {\n            await prefs.setString('visible_modules', jsonEncode(data['visible_modules']));   // PHASE12_INCIDENT_APPS\n          }\n\n          if (mounted) {\n            setState(() {\n              _perms = updated;", 1),
])

edit("rakshak_mobile/lib/screens/incident_list_screen.dart", [
 ("import", "import '../theme/app_theme.dart';\n", "import '../theme/app_theme.dart';\nimport '../services/incident_view.dart'; // PHASE12_INCIDENT_APPS\n", 1),
 ("state", "  bool isLoading = true;\n\n  @override\n  void initState() {\n    super.initState();\n    _loadAllIncidents();\n",
  "  bool isLoading = true;\n  IncidentView _view = IncidentView.defaults;\n\n  @override\n  void initState() {\n    super.initState();\n    IncidentView.load().then((v) { if (mounted) setState(() => _view = v); });\n    _loadAllIncidents();\n", 1),
 ("pcolor", "          final pColor = _getPriorityColor(priority);\n", "          final pColor = _view.severity ? _getPriorityColor(priority) : AppColors.brand;\n", 1),
 ("badge", "                      child: Text(\n                        priority,\n                        style: TextStyle(\n                          color: pColor,\n                          fontWeight: FontWeight.w900,\n                          fontSize: 14,\n                        ),\n                      ),\n",
  "                      child: _view.severity\n                          ? Text(\n                              priority,\n                              style: TextStyle(\n                                color: pColor,\n                                fontWeight: FontWeight.w900,\n                                fontSize: 14,\n                              ),\n                            )\n                          : Icon(Icons.report_problem_outlined, color: pColor, size: 22),\n", 1),
 ("place", "          final plantName = (incident['plant_name'] ?? 'Unassigned Plant').toString();\n", "          final plantName = _view.placeLabel(incident);\n", 1),
 ("place row", "                              const Icon(Icons.factory_outlined, size: 13, color: AppColors.ok),\n                              const SizedBox(width: 4),\n                              Expanded(child: Text(plantName, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: AppColors.ok, fontWeight: FontWeight.w700, fontSize: 12))),\n",
  "                              if (plantName.isNotEmpty) ...[\n                                const Icon(Icons.factory_outlined, size: 13, color: AppColors.ok),\n                                const SizedBox(width: 4),\n                                Expanded(child: Text(plantName, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: AppColors.ok, fontWeight: FontWeight.w700, fontSize: 12))),\n                              ] else\n                                const Spacer(),\n", 1),
])

edit("rakshak_mobile/lib/widgets/home_incidents_preview.dart", [
 ("import", "import '../theme/app_theme.dart';\n", "import '../theme/app_theme.dart';\nimport '../services/incident_view.dart'; // PHASE12_INCIDENT_APPS\n", 1),
 ("state", "  bool isLoading = true;\n\n  @override\n  void initState() {\n    super.initState();\n    _loadRecentIncidents();\n",
  "  bool isLoading = true;\n  IncidentView _view = IncidentView.defaults;\n\n  @override\n  void initState() {\n    super.initState();\n    IncidentView.load().then((v) { if (mounted) setState(() => _view = v); });\n    _loadRecentIncidents();\n", 1),
 ("pcolor", "              final pColor = _getPriorityColor(priority);\n", "              final pColor = _view.severity ? _getPriorityColor(priority) : AppColors.brand;\n", 1),
 ("place", "              final plantName = (incident['plant_name'] ?? 'Unassigned Plant').toString();\n", "              final plantName = _view.placeLabel(incident);\n", 1),
 ("badge", "                          child: Text(\n                            priority,\n                            style: TextStyle(\n                              color: pColor,\n                              fontWeight: FontWeight.w900,\n                              fontSize: 13,\n                            ),\n                          ),\n",
  "                          child: _view.severity\n                              ? Text(\n                                  priority,\n                                  style: TextStyle(\n                                    color: pColor,\n                                    fontWeight: FontWeight.w900,\n                                    fontSize: 13,\n                                  ),\n                                )\n                              : Icon(Icons.report_problem_outlined, color: pColor, size: 20),\n", 1),
 ("category", "                                  Expanded(\n                                    child: Text(\n                                      category,\n                                      maxLines: 1,\n                                      overflow: TextOverflow.ellipsis,\n                                      style: const TextStyle(\n                                        fontSize: 12,\n                                        fontWeight: FontWeight.w600,\n                                        color: AppColors.inkMid,\n                                      ),\n                                    ),\n                                  ),\n",
  "                                  Expanded(\n                                    child: _view.category\n                                        ? Text(\n                                            category,\n                                            maxLines: 1,\n                                            overflow: TextOverflow.ellipsis,\n                                            style: const TextStyle(\n                                              fontSize: 12,\n                                              fontWeight: FontWeight.w600,\n                                              color: AppColors.inkMid,\n                                            ),\n                                          )\n                                        : const SizedBox.shrink(),\n                                  ),\n", 1),
 ("place row", "                                  const Icon(Icons.factory_outlined, size: 13, color: AppColors.ok),\n                                  const SizedBox(width: 4),\n                                  Expanded(child: Text(plantName, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppColors.ok))),\n",
  "                                  if (plantName.isNotEmpty) ...[\n                                    const Icon(Icons.factory_outlined, size: 13, color: AppColors.ok),\n                                    const SizedBox(width: 4),\n                                    Expanded(child: Text(plantName, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppColors.ok))),\n                                  ],\n", 1),
])

edit("rakshak_mobile/lib/screens/incident_report_screen.dart", [
 ("toast", "        'Incident reported and routed to the selected plant.',\n", "        'Incident reported.',   // PHASE12_INCIDENT_APPS\n", 1),
])

# ============================ App 2 (rakshak_field) ============================
edit("rakshak_field/lib/api.dart", [
 ("plants default", "  static List<String> plants = ['Test - P1', 'Test2 - P2'];\n", "  static List<String> plants = [];   // PHASE12_INCIDENT_APPS: real plants only; empty when the industry does not route by plant\n", 1),
 ("plants set", "    if (pList != null && pList.isNotEmpty) {\n      plants = pList;\n    }\n", "    plants = pList ?? [];\n", 1),
])
edit("rakshak_field/lib/screens/incident_screen.dart", [
 ("default plant", "  late String _plantName = Api.plants.isNotEmpty ? Api.plants.first : 'Test - P1';\n", "  late String _plantName = Api.plants.isNotEmpty ? Api.plants.first : '';   // PHASE12_INCIDENT_APPS\n", 1),
 ("payload", "      'reported_at': DateTime.now().toUtc().toIso8601String(),\n      'plant_name': _plantName,\n    };\n", "      'reported_at': DateTime.now().toUtc().toIso8601String(),\n    };\n    if (_plantName.isNotEmpty) payload['plant_name'] = _plantName;\n", 1),
 ("plants list", "    final plants = Api.plants.isNotEmpty ? Api.plants : const ['Test - P1', 'Test2 - P2'];\n    final selectedPlant = plants.contains(_plantName) ? _plantName : plants.first;\n",
  "    final plants = Api.plants;\n    final selectedPlant = plants.isEmpty ? '' : (plants.contains(_plantName) ? _plantName : plants.first);\n", 1),
 ("dropdown", "      DropdownButtonFormField<String>(\n        value: selectedPlant,\n        decoration: const InputDecoration(\n          labelText: '1. Plant Name',\n          border: OutlineInputBorder(),\n        ),\n        items: [for (final p in plants) DropdownMenuItem(value: p, child: Text(p))],\n        onChanged: (v) => setState(() => _plantName = v ?? selectedPlant),\n      ),\n      const SizedBox(height: 16),\n    ];\n",
  "      if (plants.isNotEmpty) ...[\n        DropdownButtonFormField<String>(\n          value: selectedPlant,\n          decoration: const InputDecoration(\n            labelText: 'Plant',\n            border: OutlineInputBorder(),\n          ),\n          items: [for (final p in plants) DropdownMenuItem(value: p, child: Text(p))],\n          onChanged: (v) => setState(() => _plantName = v ?? selectedPlant),\n        ),\n        const SizedBox(height: 16),\n      ],\n    ];\n", 1),
])
PY
if [ "$MODE" = "--apply" ]; then cat <<M

Done. No SQL needed.
STEP A - check the server compiles and the apps analyze:
    cd backend && npx tsc --noEmit && cd ..
    cd rakshak_mobile && flutter analyze && cd ..
    cd rakshak_field && flutter analyze && cd ..
STEP B - commit and push:
    git add -A backend/src rakshak_mobile/lib rakshak_field/lib phase12_step3_incident_apps.sh
    git commit -m "feat(incidents): apps follow severity/category/plant/group switches; assigned responders see their cases"
    git push origin HEAD:dev
M
elif [ "$MODE" = "dry" ]; then echo "(dry run - nothing changed. Add --apply to do it.)"; fi
exit 0
