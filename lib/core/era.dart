import 'package:flutter/material.dart';

/// Lost City runs two servers with the same accounts: 2004 and 2005.
/// Everything that depends on which server you play reads it from here.
///
/// Unlike LostKit desktop, mobile loads worlds through the website's
/// `/client?world=N` page on both servers: the fullscreen JS in GameScreen
/// unwraps that page's `iframe.gameframe`, and both servers serve the same
/// page layout.
enum Era {
  y2004('2004', 'https://2004.lostcity.rs', Color(0xFF4A8FCC)),
  y2005('2005', 'https://2005.lostcity.rs', Color(0xFFC8A450));

  const Era(this.id, this.origin, this.color);

  /// '2004' or '2005' - also used in SharedPreferences keys, never change.
  final String id;
  final String origin;

  /// Accent used for the small era badge on the game tab.
  final Color color;

  /// Two-digit tag for tight spots, e.g. "05".
  String get short => id.substring(2);

  Era get other => this == Era.y2004 ? Era.y2005 : Era.y2004;

  String worldUrl(int world, bool highDetail) =>
      '$origin/client?world=$world&detail=${highDetail ? 'high' : 'low'}&method=0';

  String get hiscoresUrl => '$origin/api/hiscores/player/';

  static Era? fromId(String? id) {
    for (final e in Era.values) {
      if (e.id == id) return e;
    }
    return null;
  }

  /// Which server a game URL belongs to, or null if it is not a Lost City world.
  static Era? ofUrl(String? url) {
    final host = Uri.tryParse(url ?? '')?.host.toLowerCase() ?? '';
    if (host == '2005.lostcity.rs' || RegExp(r'^w\d+-2005\.lostcity\.rs$').hasMatch(host)) {
      return Era.y2005;
    }
    if (host == '2004.lostcity.rs' || RegExp(r'^w\d+-2004\.lostcity\.rs$').hasMatch(host)) {
      return Era.y2004;
    }
    return null;
  }
}

/// New installs start on 2005, like LostKit desktop.
const Era kDefaultEra = Era.y2005;

/// Settings -> "Open on": which server to load at launch.
///
/// Defaults to "Last played" (unlike desktop, which defaults to 2005): on a
/// phone, digging through settings is a chore, so an existing 2004 player keeps
/// opening on 2004, while a new install, with nothing played yet, gets 2005.
enum StartupEra {
  y2005('2005', '2005'),
  y2004('2004', '2004'),
  last('last', 'Last played');

  const StartupEra(this.id, this.label);
  final String id;
  final String label;

  static StartupEra fromId(String? id) =>
      StartupEra.values.firstWhere((s) => s.id == id, orElse: () => StartupEra.last);
}

/// A world the player can jump back to: what the game tab loads and shows.
class SavedWorld {
  final String url;
  final String label; // e.g. "W2 HD" - the era is shown separately as a badge
  const SavedWorld(this.url, this.label);

  Era get era => Era.ofUrl(url) ?? kDefaultEra;

  static SavedWorld defaultFor(Era era) => SavedWorld(era.worldUrl(2, true), 'W2 HD');
}
