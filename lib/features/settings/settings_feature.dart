import 'package:flutter/material.dart';
import '../../core/era.dart';
import '../../core/feature_registry.dart';
import '../../core/tool_defs.dart';

typedef OnToolsChanged = void Function(Set<String> visibleIds);
typedef OnStartupEraChanged = void Function(StartupEra value);

/// Settings panel - startup server, and show/hide tool tabs (like LostKit-Electron).
class SettingsFeature extends AppFeature {
  final Set<String> visibleIds;
  final OnToolsChanged onChanged;
  final StartupEra startupEra;
  final OnStartupEraChanged onStartupEraChanged;

  SettingsFeature({
    required this.visibleIds,
    required this.onChanged,
    required this.startupEra,
    required this.onStartupEraChanged,
  });

  @override
  String get title => 'Settings';
  @override
  IconData get icon => Icons.settings;

  @override
  Widget buildPanel(BuildContext context, VoidCallback onClose) {
    return SettingsPanel(
      visibleIds: visibleIds,
      onChanged: onChanged,
      startupEra: startupEra,
      onStartupEraChanged: onStartupEraChanged,
    );
  }
}

class SettingsPanel extends StatefulWidget {
  final Set<String> visibleIds;
  final OnToolsChanged onChanged;
  final StartupEra startupEra;
  final OnStartupEraChanged onStartupEraChanged;

  const SettingsPanel({
    super.key,
    required this.visibleIds,
    required this.onChanged,
    required this.startupEra,
    required this.onStartupEraChanged,
  });

  @override
  State<SettingsPanel> createState() => _SettingsPanelState();
}

class _SettingsPanelState extends State<SettingsPanel> {
  late Set<String> _visible;
  late StartupEra _startup;

  @override
  void initState() {
    super.initState();
    _visible = {...widget.visibleIds};
    _startup = widget.startupEra;
  }

  void _setStartup(StartupEra value) {
    if (value == _startup) return;
    setState(() => _startup = value);
    widget.onStartupEraChanged(value);
  }

  void _toggle(String id) {
    setState(() {
      if (_visible.contains(id)) {
        _visible.remove(id);
      } else {
        _visible.add(id);
      }
    });
    widget.onChanged({..._visible});
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(
          padding: EdgeInsets.fromLTRB(10, 10, 10, 4),
          child: Text(
            'GAME',
            style: TextStyle(
              fontFamily: 'RuneScape',
              color: Color(0xFFC8A450),
              fontSize: 11,
              letterSpacing: 2,
            ),
          ),
        ),
        const Padding(
          padding: EdgeInsets.fromLTRB(10, 0, 10, 6),
          child: Text(
            'Server to open when the app starts.',
            style: TextStyle(
              fontFamily: 'RuneScape',
              color: Color(0xFF666666),
              fontSize: 10,
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
          child: Row(
            children: [
              for (final opt in StartupEra.values) ...[
                if (opt != StartupEra.values.first) const SizedBox(width: 4),
                Expanded(
                  flex: opt == StartupEra.last ? 3 : 2,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => _setStartup(opt),
                    child: Container(
                      height: 30,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: _startup == opt
                            ? const Color(0xFFCC0000)
                            : const Color(0xFF2A2A2A),
                        border: Border.all(
                            color: _startup == opt
                                ? const Color(0xFFCC0000)
                                : const Color(0xFF444444)),
                      ),
                      child: Text(
                        opt.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: 'RuneScape',
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                          color: _startup == opt
                              ? Colors.white
                              : const Color(0xFF999999),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        const Divider(color: Color(0xFF222222), height: 1),
        const Padding(
          padding: EdgeInsets.fromLTRB(10, 10, 10, 4),
          child: Text(
            'TOOLS',
            style: TextStyle(
              fontFamily: 'RuneScape',
              color: Color(0xFFC8A450),
              fontSize: 11,
              letterSpacing: 2,
            ),
          ),
        ),
        const Padding(
          padding: EdgeInsets.fromLTRB(10, 0, 10, 6),
          child: Text(
            'Tap to show or hide tabs in the side list.',
            style: TextStyle(
              fontFamily: 'RuneScape',
              color: Color(0xFF666666),
              fontSize: 10,
            ),
          ),
        ),
        const Divider(color: Color(0xFF222222), height: 1),
        Expanded(
          child: ListView.separated(
            padding: EdgeInsets.zero,
            itemCount: kWebTools.length,
            separatorBuilder: (_, __) =>
                const Divider(color: Color(0xFF1C1C1C), height: 1),
            itemBuilder: (ctx, i) {
              final tool = kWebTools[i];
              final on = _visible.contains(tool.id);
              return InkWell(
                onTap: () => _toggle(tool.id),
                splashColor: const Color(0x22CC0000),
                highlightColor: const Color(0x11CC0000),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
                  child: Row(
                    children: [
                      Opacity(
                        opacity: on ? 1.0 : 0.4,
                        child: Image.asset(
                          tool.iconAsset,
                          width: 20,
                          height: 20,
                          errorBuilder: (_, __, ___) => const Icon(
                              Icons.web,
                              color: Color(0xFF888888),
                              size: 18),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          tool.label,
                          style: TextStyle(
                            fontFamily: 'RuneScape',
                            color: on
                                ? const Color(0xFFE0D5A0)
                                : const Color(0xFF666666),
                            fontSize: 12,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      _Switch(on: on),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

/// Small RuneScape-themed on/off pill.
class _Switch extends StatelessWidget {
  final bool on;
  const _Switch({required this.on});

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 150),
      width: 40,
      height: 20,
      decoration: BoxDecoration(
        color: on ? const Color(0x3344CC44) : const Color(0xFF1A1A1A),
        border: Border.all(
          color: on ? const Color(0xFF44CC44) : const Color(0xFF444444),
        ),
      ),
      child: Stack(
        children: [
          AnimatedAlign(
            duration: const Duration(milliseconds: 150),
            alignment: on ? Alignment.centerRight : Alignment.centerLeft,
            child: Container(
              width: 16,
              height: 16,
              margin: const EdgeInsets.all(1),
              color: on ? const Color(0xFF44CC44) : const Color(0xFF555555),
            ),
          ),
        ],
      ),
    );
  }
}
