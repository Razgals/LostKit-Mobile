import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import '../../core/era.dart';
import '../../core/feature_registry.dart';
import 'world_model.dart';

typedef OnWorldSelected = void Function(String url, String title);

String buildWorldUrl(Era era, int worldId, bool highDetail) =>
    era.worldUrl(worldId, highDetail);

/// The world's own host, for a ping that measures the server you would play on.
String _pingUrl(Era era, int worldId) => 'https://w$worldId-${era.id}.lostcity.rs/';

// ── World lists ─────────────────────────────────────────────────────────────
// 2004 has a JSON world list on LostHQ; 2005 has none yet, so read the official
// server list page. Its world numbers and locations match 2004's, so if the
// page can't be read the fixed list below still lets you pick a world, just
// without player counts.

const _worlds2005Fallback = [
  (1, 'US (East)', false),
  (2, 'US (East)', true),
  (3, 'Finland', true),
  (5, 'Australia', true),
  (7, 'Singapore', true),
];

Future<List<World>> _fetch2004() async {
  final res = await http
      .get(Uri.parse('https://2004.losthq.rs/pages/api/worlds.php'))
      .timeout(const Duration(seconds: 8));
  if (res.statusCode != 200) throw Exception('worlds ${res.statusCode}');
  final List<dynamic> data = jsonDecode(res.body);
  return data.map((j) => World.fromJson(j)).toList();
}

List<World> _parse2005ServerList(String html) {
  final membersAt = html.indexOf(RegExp(r'Members Worlds', caseSensitive: false));
  final locations = RegExp(r'gamewin/[a-z]+\.svg[^>]*>\s*([^<]+?)\s*</td>', caseSensitive: false)
      .allMatches(html)
      .map((m) => (at: m.start, name: m.group(1)!.replaceAll('&nbsp;', ' ').trim()))
      .toList();
  final rows = RegExp(
    r'<td[^>]*>\s*(?:<a [^>]*href="/client\?world=(\d+)[^"]*"[^>]*>)?\s*World\s+(\d+)\s*(?:</a>)?\s*</td>\s*<td[^>]*>\s*([^<]*?)\s*</td>',
    caseSensitive: false,
  ).allMatches(html);

  final list = <World>[];
  for (final m in rows) {
    final status = m.group(3) ?? '';
    // A world without a link is offline: leave it out, it can't be joined.
    if (m.group(1) == null || RegExp('offline', caseSensitive: false).hasMatch(status)) continue;
    final id = int.parse(m.group(2)!);
    final loc = locations.where((l) => l.at < m.start).lastOrNull;
    final count = RegExp(r'(\d+)\s*players?', caseSensitive: false).firstMatch(status);
    list.add(World(
      id: id,
      count: count != null ? int.parse(count.group(1)!) : 0,
      p2p: membersAt != -1 && m.start > membersAt,
      hd: Era.y2005.worldUrl(id, true),
      ld: Era.y2005.worldUrl(id, false),
      location: loc?.name ?? '',
    ));
  }
  return list;
}

Future<List<World>> _fetch2005() async {
  try {
    final res = await http
        .get(Uri.parse('${Era.y2005.origin}/serverlist?hires.x=100&hires.y=77&method=0'))
        .timeout(const Duration(seconds: 8));
    if (res.statusCode == 200) {
      final parsed = _parse2005ServerList(res.body);
      if (parsed.isNotEmpty) return parsed;
    }
  } catch (_) {}
  return [
    for (final (id, loc, p2p) in _worlds2005Fallback)
      World(
        id: id,
        count: -1,
        p2p: p2p,
        hd: Era.y2005.worldUrl(id, true),
        ld: Era.y2005.worldUrl(id, false),
        location: loc,
      ),
  ];
}

// ── Feature ─────────────────────────────────────────────────────────────────

class WorldSwitcherFeature extends AppFeature {
  final OnWorldSelected onWorldSelected;

  /// The world the game tab is on now.
  final SavedWorld current;

  /// The last world played on each server, for one-tap "Resume".
  final Map<Era, SavedWorld> lastWorlds;

  WorldSwitcherFeature({
    required this.onWorldSelected,
    required this.current,
    required this.lastWorlds,
  });

  @override
  String get title => 'World Switcher';
  @override
  IconData get icon => Icons.public;
  @override
  String? get iconAsset => 'assets/worldswitch.png';

  @override
  Widget buildPanel(BuildContext context, VoidCallback onClose) {
    return WorldSwitcherPanel(
      current: current,
      lastWorlds: lastWorlds,
      onWorldSelected: (url, title) {
        onWorldSelected(url, title);
        onClose();
      },
    );
  }
}

class WorldSwitcherPanel extends StatefulWidget {
  final OnWorldSelected onWorldSelected;
  final SavedWorld current;
  final Map<Era, SavedWorld> lastWorlds;

  const WorldSwitcherPanel({
    super.key,
    required this.onWorldSelected,
    required this.current,
    required this.lastWorlds,
  });

  @override
  State<WorldSwitcherPanel> createState() => _WorldSwitcherPanelState();
}

class _WorldSwitcherPanelState extends State<WorldSwitcherPanel> {
  late Era _era;
  List<World> _worlds = [];
  bool _loading = true;
  bool _error = false;
  bool _membersOnly = true;
  bool _highDetail = true;

  // Each load gets a number so a slow answer for the server you just switched
  // away from can't overwrite the list you are looking at.
  int _loadGen = 0;

  // Live ping - re-measure latency for every world on a short interval so the
  // numbers stay real-time (like the ping shown next to the hamburger button).
  Timer? _pingTimer;
  static const Duration _pingInterval = Duration(seconds: 4);

  @override
  void initState() {
    super.initState();
    _era = widget.current.era;
    _highDetail = !widget.current.label.contains('LD');
    _loadWorlds();
  }

  @override
  void dispose() {
    _pingTimer?.cancel();
    super.dispose();
  }

  void _selectEra(Era era) {
    if (era == _era) return;
    setState(() {
      _era = era;
      _worlds = [];
    });
    _loadWorlds();
  }

  void _startLivePing() {
    _pingTimer?.cancel();
    _pingTimer = Timer.periodic(_pingInterval, (_) {
      if (!mounted) return;
      for (final world in _worlds) {
        _measureLatency(world);
      }
    });
  }

  Future<void> _loadWorlds() async {
    final gen = ++_loadGen;
    final era = _era;
    _pingTimer?.cancel();
    setState(() {
      _loading = true;
      _error = false;
    });
    try {
      final worlds = era == Era.y2005 ? await _fetch2005() : await _fetch2004();
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _worlds = worlds;
        _loading = false;
        // 2005 may have a single free world: if the chosen tab is empty,
        // show the other one rather than a blank list.
        if (_filtered.isEmpty && _worlds.isNotEmpty) _membersOnly = !_membersOnly;
      });
      for (final world in _worlds) {
        _measureLatency(world);
      }
      _startLivePing();
    } catch (_) {
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _loading = false;
        _error = true;
      });
    }
  }

  Future<void> _measureLatency(World world) async {
    final era = _era;
    try {
      final start = DateTime.now().millisecondsSinceEpoch;
      await http.head(Uri.parse(_pingUrl(era, world.id))).timeout(const Duration(seconds: 5));
      final lat = DateTime.now().millisecondsSinceEpoch - start;
      if (mounted && era == _era) setState(() => world.latency = lat);
    } catch (_) {
      if (mounted && era == _era) setState(() => world.latency = -1);
    }
  }

  List<World> get _filtered =>
      _worlds.where((w) => _membersOnly ? w.p2p : !w.p2p).toList();

  int get _totalPlayers =>
      _filtered.fold(0, (sum, w) => sum + (w.count < 0 ? 0 : w.count));

  bool get _countsKnown => _worlds.every((w) => w.count >= 0);

  @override
  Widget build(BuildContext context) {
    final playingEra = widget.current.era;
    // Offer a one-tap way back to the last world on the server you are
    // looking at, when that isn't the server you are playing right now.
    final resume = _era != playingEra ? widget.lastWorlds[_era] : null;

    return Column(
      children: [
        // ── Server: 2005 / 2004 ──────────────────────────────────────
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
          child: Row(
            children: [
              for (final era in const [Era.y2005, Era.y2004]) ...[
                if (era != Era.y2005) const SizedBox(width: 4),
                Expanded(
                  child: _EraBtn(
                    era: era,
                    active: _era == era,
                    playing: playingEra == era,
                    onTap: () => _selectEra(era),
                  ),
                ),
              ],
            ],
          ),
        ),

        if (resume != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 0),
            child: _ResumeTile(
              world: resume,
              onTap: () => widget.onWorldSelected(resume.url, resume.label),
            ),
          ),

        Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  _SquareBtn(
                      label: 'Free',
                      active: !_membersOnly,
                      onTap: () => setState(() => _membersOnly = false)),
                  const SizedBox(width: 4),
                  _SquareBtn(
                      label: 'Members',
                      active: _membersOnly,
                      onTap: () => setState(() => _membersOnly = true)),
                  const Spacer(),
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _loadWorlds,
                    child: const Padding(
                      padding: EdgeInsets.all(4),
                      child: Icon(Icons.refresh, color: Color(0xFFCC0000), size: 20),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  const Text('Detail:',
                      style: TextStyle(
                          color: Color(0xFF888888),
                          fontSize: 11,
                          fontFamily: 'RuneScape')),
                  const SizedBox(width: 6),
                  _SquareBtn(
                      label: 'HD',
                      active: _highDetail,
                      onTap: () => setState(() => _highDetail = true)),
                  const SizedBox(width: 4),
                  _SquareBtn(
                      label: 'LD',
                      active: !_highDetail,
                      onTap: () => setState(() => _highDetail = false)),
                ],
              ),
            ],
          ),
        ),

        if (!_loading && !_error)
          Padding(
            padding: const EdgeInsets.only(left: 8, bottom: 4),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                _countsKnown
                    ? 'Total: $_totalPlayers online'
                    : 'Player counts unavailable',
                style: const TextStyle(
                    fontSize: 10,
                    color: Color(0xFF666666),
                    fontFamily: 'RuneScape'),
              ),
            ),
          ),

        Expanded(
          child: _loading
              ? const Center(
                  child: CircularProgressIndicator(color: Color(0xFFCC0000)))
              : _error
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.error_outline,
                              color: Color(0xFFFF4444), size: 26),
                          const SizedBox(height: 8),
                          const Text('Failed to load worlds',
                              style: TextStyle(
                                  color: Color(0xFFFF4444),
                                  fontSize: 11,
                                  fontFamily: 'RuneScape')),
                          const SizedBox(height: 10),
                          GestureDetector(
                            onTap: _loadWorlds,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 14, vertical: 6),
                              color: const Color(0xFFCC0000),
                              child: const Text('Retry',
                                  style: TextStyle(
                                      color: Colors.white,
                                      fontSize: 12,
                                      fontFamily: 'RuneScape')),
                            ),
                          ),
                        ],
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      itemCount: _filtered.length,
                      itemBuilder: (ctx, i) {
                        final world = _filtered[i];
                        final url = buildWorldUrl(_era, world.id, _highDetail);
                        final label =
                            'W${world.id} ${_highDetail ? 'HD' : 'LD'}';
                        final here = playingEra == _era &&
                            widget.current.label.startsWith('W${world.id} ');
                        return _WorldTile(
                            world: world,
                            current: here,
                            onTap: () =>
                                widget.onWorldSelected(url, label));
                      },
                    ),
        ),
      ],
    );
  }
}

/// Big, full-width server button. A dot marks the server you are playing.
class _EraBtn extends StatelessWidget {
  final Era era;
  final bool active;
  final bool playing;
  final VoidCallback onTap;
  const _EraBtn({
    required this.era,
    required this.active,
    required this.playing,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        height: 34,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: active ? const Color(0xFFCC0000) : const Color(0xFF2A2A2A),
          border: Border.all(
              color: active ? const Color(0xFFCC0000) : const Color(0xFF444444)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(era.id,
                style: TextStyle(
                  fontFamily: 'RuneScape',
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                  color: active ? Colors.white : const Color(0xFF999999),
                )),
            if (playing) ...[
              const SizedBox(width: 6),
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: active ? Colors.white : const Color(0xFF44CC44),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// "Resume W2 HD" - jumps straight back to your last world on this server.
class _ResumeTile extends StatelessWidget {
  final SavedWorld world;
  final VoidCallback onTap;
  const _ResumeTile({required this.world, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: const Color(0xFF1E1A10),
          border: Border.all(color: const Color(0xFF8B6914)),
        ),
        child: Row(
          children: [
            const Icon(Icons.play_arrow, color: Color(0xFFC8A450), size: 18),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                'Resume ${world.label} on ${world.era.id}',
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontFamily: 'RuneScape',
                  fontSize: 12,
                  color: Color(0xFFE0D5A0),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SquareBtn extends StatelessWidget {
  final String label;
  final bool active;
  final VoidCallback onTap;
  const _SquareBtn(
      {required this.label, required this.active, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding:
            const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: active
              ? const Color(0xFFCC0000)
              : const Color(0xFF2A2A2A),
          border: Border.all(
              color: active
                  ? const Color(0xFFCC0000)
                  : const Color(0xFF444444)),
        ),
        child: Text(label,
            style: TextStyle(
              fontFamily: 'RuneScape',
              fontSize: 11,
              color:
                  active ? Colors.white : const Color(0xFF888888),
              fontWeight: active
                  ? FontWeight.bold
                  : FontWeight.normal,
            )),
      ),
    );
  }
}

class _WorldTile extends StatelessWidget {
  final World world;
  final bool current;
  final VoidCallback onTap;
  const _WorldTile(
      {required this.world, required this.onTap, this.current = false});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 1),
        padding:
            const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        decoration: BoxDecoration(
          color: current ? const Color(0xFF2A1A1A) : const Color(0xFF1E1E1E),
          border: Border.all(
              color: current ? const Color(0xFFCC0000) : const Color(0xFF2A2A2A)),
        ),
        child: Row(
          children: [
            Text('W${world.id}',
                style: const TextStyle(
                    fontFamily: 'RuneScape',
                    fontWeight: FontWeight.bold,
                    color: Color(0xFFE0D5A0),
                    fontSize: 12)),
            const SizedBox(width: 8),
            Text(world.countLabel,
                style: const TextStyle(
                    fontFamily: 'RuneScape',
                    color: Color(0xFF888888),
                    fontSize: 11)),
            if (world.location.isNotEmpty) ...[
              const SizedBox(width: 8),
              Flexible(
                child: Text(world.location,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontFamily: 'RuneScape',
                        color: Color(0xFF555555),
                        fontSize: 10)),
              ),
            ],
            const Spacer(),
            Text(world.latencyLabel,
                style: TextStyle(
                    fontFamily: 'RuneScape',
                    color: world.latencyColor,
                    fontSize: 11,
                    fontWeight: FontWeight.bold)),
          ],
        ),
      ),
    );
  }
}
