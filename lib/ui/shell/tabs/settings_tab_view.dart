import 'package:material_ui/material_ui.dart';

import '../../../data/settings/settings_controller.dart';
import '../../settings/settings_page.dart';
import '../../widgets/center_card.dart';

/// Renders the [SettingsPage] as a workspace centre card.
///
/// Unlike map / flight-plan tabs which get their own toolbar, the settings tab
/// has no toolbar — it fills the workspace centre directly, matching VS Code's
/// settings tab layout.
class SettingsTabView extends StatefulWidget {
  const SettingsTabView({
    super.key,
    required this.controller,
    this.initialSection = SettingsSection.general,
    this.initialDataTab,
  });

  final SettingsController controller;

  /// Which section to show when the tab first opens. Only read once on
  /// [initState]; subsequent section changes come from the user's own nav.
  final SettingsSection initialSection;

  /// Initial tab when [initialSection] is [SettingsSection.data].
  final SettingsDataTab? initialDataTab;

  @override
  State<SettingsTabView> createState() => SettingsTabViewState();
}

/// Public state so an external caller (e.g. the gear menu's "About" action)
/// can ask the live settings tab to jump to a specific section without a
/// rebuild via key.
class SettingsTabViewState extends State<SettingsTabView> {
  late SettingsSection _section;
  SettingsDataTab? _dataTab;

  @override
  void initState() {
    super.initState();
    _section = widget.initialSection;
    _dataTab = widget.initialDataTab;
  }

  /// Jump to a specific section. Called when the gear menu's "About" entry is
  /// picked and the settings tab is already open. [dataTab] selects the tab
  /// when jumping into the Data section.
  void goToSection(SettingsSection section, {SettingsDataTab? dataTab}) {
    setState(() {
      _section = section;
      if (dataTab != null) _dataTab = dataTab;
    });
  }

  @override
  Widget build(BuildContext context) {
    return CenterCard(
      child: SettingsPage(
        controller: widget.controller,
        section: _section,
        onChangeSection: (s) => setState(() => _section = s),
        dataTab: _dataTab,
      ),
    );
  }
}
