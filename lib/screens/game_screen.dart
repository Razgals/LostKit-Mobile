import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:gal/gal.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:vibration/vibration.dart';
import '../core/era.dart';
import '../core/feature_registry.dart';
import '../core/tool_defs.dart';
import '../features/world_switcher/world_switcher_feature.dart';
import '../features/hiscores/hiscores_feature.dart';
import '../features/zoom/zoom_feature.dart';
import '../features/afk_timer/afk_timer_feature.dart';
import '../features/settings/settings_feature.dart';
import '../widgets/side_panel_drawer.dart';

class GameScreen extends StatefulWidget {
  const GameScreen({super.key});

  @override
  State<GameScreen> createState() => _GameScreenState();
}

class _GameScreenState extends State<GameScreen> {
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();

  // ── Game WebView ───────────────────────────────────────────────────────────
  InAppWebViewController? _webViewController;
  String _currentUrl        = SavedWorld.defaultFor(kDefaultEra).url;
  String _currentWorldLabel = SavedWorld.defaultFor(kDefaultEra).label;
  bool   _pageLoading       = true;

  // The game WebView is only created once saved prefs are read, so it opens
  // straight on the right server and world instead of W2 first.
  bool   _prefsLoaded       = false;

  // ── 2004 / 2005 ───────────────────────────────────────────────────────────
  // Each server remembers its own last world, so switching back is one tap
  // (World Switcher -> "Resume").
  final Map<Era, SavedWorld> _lastWorlds = {};
  StartupEra _startupEra = StartupEra.last;

  Era        get _currentEra   => Era.ofUrl(_currentUrl) ?? kDefaultEra;
  SavedWorld get _currentWorld => SavedWorld(_currentUrl, _currentWorldLabel);
  bool   _screenshotFlash   = false;
  int    _loadGen           = 0;

  // ── Tabs ──────────────────────────────────────────────────────────────────
  // index 0 = game, 1..N = visible web tools (see _visibleTools).
  int  _activeTab    = 0;
  bool _tabsVisible  = true;
  bool _rightVisible = true;

  // Which tools are shown in the side list (by ToolDef.id). Default = all.
  Set<String> _visibleToolIds = kWebTools.map((t) => t.id).toSet();

  // Per-tool zoom keyed by tool id ('game' for the game tab).
  final Map<String, double> _zoom = {};

  List<ToolDef> get _visibleTools =>
      kWebTools.where((t) => _visibleToolIds.contains(t.id)).toList();

  String get _activeToolId =>
      _activeTab == 0 ? 'game' : _visibleTools[_activeTab - 1].id;

  double _zoomFor(String id) => _zoom[id] ?? kDefaultZoom[id] ?? 1.0;

  // Per-tool WebView controllers + loading states (keyed by tool id).
  final Map<String, InAppWebViewController?> _toolControllers = {};
  final Map<String, bool> _toolLoading = {};

  // ── Ping ──────────────────────────────────────────────────────────────────
  int?   _pingMs;
  Timer? _pingTimer;
  // Follows the server being played.
  String get _pingHost => '${_currentEra.origin}/';

  // ── AFK Timer ─────────────────────────────────────────────────────────────
  AfkTimerSettings _afkSettings = const AfkTimerSettings();
  int    _afkRemaining = 90;
  bool   _afkAlerted   = false;
  Timer? _afkTimer;
  final AudioPlayer _audioPlayer = AudioPlayer();

  // ── JS ────────────────────────────────────────────────────────────────────
  static const String _fullscreenJS = r'''
    (function makeFullscreen() {
      var iframe = document.querySelector('iframe.gameframe');
      if (!iframe) { setTimeout(makeFullscreen, 300); return; }

      iframe.style.cssText =
        'position:fixed!important;top:0!important;left:0!important;' +
        'width:100%!important;height:100%!important;' +
        'border:none!important;margin:0!important;padding:0!important;' +
        'z-index:1!important;display:block!important;';

      var header = document.querySelector('.gameframe-top');
      if (header) header.style.setProperty('display', 'none', 'important');

      document.body.style.cssText =
        'margin:0!important;padding:0!important;' +
        'overflow:hidden!important;background:#000!important;' +
        'touch-action:none!important;';
      document.documentElement.style.cssText =
        'margin:0!important;padding:0!important;' +
        'overflow:hidden!important;touch-action:none!important;';

      if (!window._lkScrollLocked) {
        window._lkScrollLocked = true;
        document.addEventListener('touchmove', function(e) {
          var node = e.target;
          while (node) {
            if (node.tagName === 'IFRAME') return;
            node = node.parentElement;
          }
          e.preventDefault();
        }, { passive: false });
      }

      window._lkReady = true;
    })();
  ''';

  // ── Screenshot JS ────────────────────────────────────────────────────────
  // The WebView's own capture comes out black on 2005: its game page draws on
  // an opaque canvas (alpha: false), which Android composites on the GPU where
  // the capture can't see it. So ask the game itself for its pixels, as the
  // site's own screenshot button does (canvas.toDataURL).
  //
  // The game runs in a cross-origin iframe, so the app can't read its canvas
  // from the page. This listener is injected into that iframe and hands the
  // canvas to its parent page when asked.
  static const String _shotListenerJS = r'''
    (function() {
      if (window.top === window || window._lkShotListener) return;
      window._lkShotListener = true;
      window.addEventListener('message', function(e) {
        var d = e.data;
        if (!d || !d.lkShotReq || e.source !== window.parent) return;
        var png = null;
        try {
          var c = document.querySelector('canvas#canvas') || document.querySelector('canvas');
          if (c && c.toDataURL) png = c.toDataURL('image/png');
        } catch (_) {}
        e.source.postMessage({ lkShotId: d.lkShotReq, png: png }, '*');
      });
    })();
  ''';

  // Runs in the page: asks the game iframe for a PNG; null if it doesn't answer.
  static const String _requestShotJS = r'''
    var f = document.querySelector('iframe.gameframe');
    if (!f || !f.contentWindow) return null;
    var id = 'lk' + Date.now();
    return await new Promise(function(resolve) {
      function onMsg(e) {
        var d = e.data;
        if (!d || d.lkShotId !== id) return;
        clearTimeout(timer);
        window.removeEventListener('message', onMsg);
        resolve(d.png || null);
      }
      var timer = setTimeout(function() {
        window.removeEventListener('message', onMsg);
        resolve(null);
      }, 2000);
      window.addEventListener('message', onMsg);
      f.contentWindow.postMessage({ lkShotReq: id }, '*');
    });
  ''';

  static String _zoomJS(double zoom) =>
      "document.documentElement.style.setProperty('zoom', '$zoom', 'important');";

  // ── Pinch-to-wheel + single-finger pan JS (Leaflet-style maps) ──────────────
  // Two fingers  → WheelEvent (zoom in/out)
  // One finger   → mousedown/mousemove/mouseup (pan the map)
  static const String _pinchToWheelJS = r'''
    (function() {
      if (window._pinchWheelActive) return;
      window._pinchWheelActive = true;

      var lastDist   = null;
      var rafPending = false;
      var pendingDelta = 0;
      var pendingCx = 0;
      var pendingCy = 0;

      // ── Single-finger pan ──────────────────────────────────────────
      var panning    = false;
      var panTarget  = null;

      function mouseEvt(type, touch) {
        return new MouseEvent(type, {
          bubbles: true, cancelable: true, view: window,
          clientX: touch.clientX, clientY: touch.clientY,
          screenX: touch.screenX, screenY: touch.screenY,
          buttons: type === 'mouseup' ? 0 : 1,
          button : 0,
        });
      }

      document.addEventListener('touchstart', function(e) {
        if (e.touches.length === 1) {
          // Single finger — start pan
          panning   = true;
          panTarget = document.elementFromPoint(
              e.touches[0].clientX, e.touches[0].clientY) || document.body;
          panTarget.dispatchEvent(mouseEvt('mousedown', e.touches[0]));
        } else if (e.touches.length === 2) {
          // Two fingers — cancel any pan, start pinch
          if (panning && panTarget) {
            panTarget.dispatchEvent(mouseEvt('mouseup', e.touches[0]));
            panning = false; panTarget = null;
          }
          lastDist = dist(e.touches);
          e.preventDefault();
        }
      }, { passive: false });

      document.addEventListener('touchmove', function(e) {
        if (e.touches.length === 1 && panning && panTarget) {
          e.preventDefault();
          panTarget.dispatchEvent(mouseEvt('mousemove', e.touches[0]));
        } else if (e.touches.length === 2) {
          e.preventDefault();
          if (lastDist === null) return;
          var newDist = dist(e.touches);
          var ratio   = newDist / lastDist;
          lastDist    = newDist;
          if (Math.abs(ratio - 1) < 0.005) return;
          pendingDelta = -(ratio - 1) * 80;
          pendingCx = (e.touches[0].clientX + e.touches[1].clientX) / 2;
          pendingCy = (e.touches[0].clientY + e.touches[1].clientY) / 2;
          if (!rafPending) {
            rafPending = true;
            requestAnimationFrame(fireWheel);
          }
        }
      }, { passive: false });

      document.addEventListener('touchend', function(e) {
        if (e.touches.length === 0 && panning && panTarget) {
          panTarget.dispatchEvent(mouseEvt('mouseup', e.changedTouches[0]));
          panning = false; panTarget = null;
        }
        if (e.touches.length < 2) lastDist = null;
      }, { passive: true });

      // ── Helpers ────────────────────────────────────────────────────
      function dist(t) {
        var dx = t[0].clientX - t[1].clientX;
        var dy = t[0].clientY - t[1].clientY;
        return Math.sqrt(dx * dx + dy * dy);
      }

      function fireWheel() {
        rafPending = false;
        var target = document.elementFromPoint(pendingCx, pendingCy) || document.body;
        target.dispatchEvent(new WheelEvent('wheel', {
          bubbles: true, cancelable: true,
          clientX: pendingCx, clientY: pendingCy,
          deltaY: pendingDelta, deltaMode: 0,
        }));
      }
    })();
  ''';

  // ── Lifecycle ─────────────────────────────────────────────────────────────

  @override
  void initState() {
    super.initState();
    _loadPrefs();
    _registerFeatures();
    _startPing();
    _initAudio();
  }

  Future<void> _initAudio() async {
    await _audioPlayer.setReleaseMode(ReleaseMode.stop);
    await _audioPlayer.setSource(AssetSource('sounds/afk_alert.mp3'));
    debugPrint('AFK audio pre-loaded OK');
  }

  @override
  void dispose() {
    _pingTimer?.cancel();
    _afkTimer?.cancel();
    _audioPlayer.dispose();
    super.dispose();
  }

  // ── Prefs ─────────────────────────────────────────────────────────────────

  Future<void> _loadPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    // Last world played overall (key kept from before 2005 support).
    final url   = prefs.getString('last_world_url');
    final label = prefs.getString('last_world_label');

    // Last world per server. Installs from before 2005 support only have the
    // overall one: file it under the server it belongs to.
    final lastWorlds = <Era, SavedWorld>{};
    for (final era in Era.values) {
      final u = prefs.getString('last_world_url_${era.id}');
      final l = prefs.getString('last_world_label_${era.id}');
      if (u != null && l != null && Era.ofUrl(u) == era) lastWorlds[era] = SavedWorld(u, l);
    }
    final lastEra = Era.ofUrl(url);
    if (url != null && label != null && lastEra != null) {
      lastWorlds.putIfAbsent(lastEra, () => SavedWorld(url, label));
    }

    final startup = StartupEra.fromId(prefs.getString('startup_era'));
    final Era openEra = switch (startup) {
      StartupEra.y2005 => Era.y2005,
      StartupEra.y2004 => Era.y2004,
      StartupEra.last  => lastEra ?? kDefaultEra,
    };
    final open = lastWorlds[openEra] ?? SavedWorld.defaultFor(openEra);

    // Someone who played 2004 before this update keeps opening on 2004, so
    // tell them once that 2005 is there.
    final show2005Hint = openEra == Era.y2004 &&
        !lastWorlds.containsKey(Era.y2005) &&
        !(prefs.getBool('seen_2005_hint') ?? false);

    final afkThreshold  = prefs.getInt('afk_threshold')  ?? 10;
    final afkSound      = prefs.getBool('afk_sound')      ?? true;
    final afkVibration  = prefs.getBool('afk_vibration')  ?? true;

    final savedVisible = prefs.getStringList('visible_tools');

    if (mounted) {
      setState(() {
        _lastWorlds
          ..clear()
          ..addAll(lastWorlds);
        _startupEra        = startup;
        _currentUrl        = open.url;
        _currentWorldLabel = open.label;
        _prefsLoaded       = true;
        // Visible tools (only keep ids that still exist in the master list)
        if (savedVisible != null) {
          final valid = kWebTools.map((t) => t.id).toSet();
          _visibleToolIds = savedVisible.where(valid.contains).toSet();
        }
        // Per-tool zoom values
        _zoom['game'] = prefs.getDouble('zoom_game') ?? kDefaultZoom['game']!;
        for (final t in kWebTools) {
          _zoom[t.id] = prefs.getDouble('zoom_${t.id}') ?? 1.0;
        }
        _afkSettings = AfkTimerSettings(
          enabled          : false, // always off on startup
          soundEnabled     : afkSound,
          vibrationEnabled : afkVibration,
          thresholdSeconds : afkThreshold,
          durationSeconds  : 90,
        );
        _afkRemaining = _afkSettings.durationSeconds;
        _activeTab = _activeTab.clamp(0, _visibleTools.length);
      });
      _registerFeatures();
      _measurePing();
      if (show2005Hint) {
        await prefs.setBool('seen_2005_hint', true);
        _show2005Hint();
      }
    }
  }

  void _show2005Hint() {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: const Text(
          '2005 worlds are here! Open the menu > World Switcher > 2005.',
          style: TextStyle(fontFamily: 'RuneScape', fontSize: 12, color: Color(0xFFE0D5A0)),
        ),
        action: SnackBarAction(
          label: 'SHOW',
          textColor: const Color(0xFFC8A450),
          onPressed: _openPanel,
        ),
        backgroundColor: const Color(0xFF1A1A1A),
        duration: const Duration(seconds: 8),
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.only(bottom: 20, left: 80, right: 80),
        shape: const RoundedRectangleBorder(borderRadius: BorderRadius.zero),
      ),
    );
  }

  Future<void> _saveLastWorld(String url, String label) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('last_world_url',   url);
    await prefs.setString('last_world_label', label);
    final era = Era.ofUrl(url);
    if (era != null) {
      await prefs.setString('last_world_url_${era.id}',   url);
      await prefs.setString('last_world_label_${era.id}', label);
    }
  }

  Future<void> _onStartupEraChanged(StartupEra value) async {
    setState(() => _startupEra = value);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('startup_era', value.id);
    _registerFeatures();
  }

  Future<void> _saveAfkSettings(AfkTimerSettings s) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt ('afk_threshold',  s.thresholdSeconds);
    await prefs.setBool('afk_sound',      s.soundEnabled);
    await prefs.setBool('afk_vibration',  s.vibrationEnabled);
  }

  // ── Features ──────────────────────────────────────────────────────────────

  void _registerFeatures() {
    FeatureRegistry.features.clear();
    FeatureRegistry.registerAll([
      WorldSwitcherFeature(
        onWorldSelected: _onWorldSelected,
        current        : _currentWorld,
        lastWorlds     : Map.of(_lastWorlds),
      ),
      HiscoresFeature(era: _currentEra),
      ZoomFeature(
        currentZoom   : _zoomFor(_activeToolId),
        onZoomChanged : _onZoomChanged,
      ),
      AfkTimerFeature(
        settings         : _afkSettings,
        onSettingsChanged: _onAfkSettingsChanged,
      ),
      SettingsFeature(
        visibleIds         : _visibleToolIds,
        onChanged          : _onToolsChanged,
        startupEra         : _startupEra,
        onStartupEraChanged: _onStartupEraChanged,
      ),
    ]);
  }

  void _onWorldSelected(String url, String label) {
    final eraChanged = Era.ofUrl(url) != _currentEra;
    _saveLastWorld(url, label);
    setState(() {
      _currentUrl        = url;
      _currentWorldLabel = label;
      _pageLoading       = true;
      final era = Era.ofUrl(url);
      if (era != null) _lastWorlds[era] = SavedWorld(url, label);
      // Picking a world should land you in the game, even from a tool tab.
      _activeTab         = 0;
    });
    _webViewController?.loadUrl(urlRequest: URLRequest(url: WebUri(url)));
    _registerFeatures();
    if (eraChanged) {
      _pingMs = null;
      _measurePing();
    }
  }

  void _onZoomChanged(double zoom) async {
    final id = _activeToolId;
    setState(() => _zoom[id] = zoom);
    _controllerForTab(_activeTab)?.evaluateJavascript(source: _zoomJS(zoom));
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble('zoom_$id', zoom);
    _registerFeatures();
  }

  Future<void> _onToolsChanged(Set<String> ids) async {
    final activeId = _activeToolId;
    setState(() {
      _visibleToolIds = ids;
      // If the active tool was just hidden, fall back to the game tab.
      if (activeId != 'game' && !ids.contains(activeId)) {
        _activeTab = 0;
      } else {
        _activeTab = _activeTab.clamp(0, _visibleTools.length);
      }
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('visible_tools', ids.toList());
    _registerFeatures();
  }

  void _onAfkSettingsChanged(AfkTimerSettings next) {
    setState(() => _afkSettings = next);
    _saveAfkSettings(next);
    if (next.enabled) {
      _resetAfkTimer();
    } else {
      _afkTimer?.cancel();
      setState(() {
        _afkRemaining = next.durationSeconds;
        _afkAlerted   = false;
      });
    }
    _registerFeatures();
  }

  void _openPanel() {
    _registerFeatures();
    _scaffoldKey.currentState?.openDrawer();
  }

  // ── Tab helpers ───────────────────────────────────────────────────────────

  InAppWebViewController? _controllerForTab(int tab) {
    if (tab == 0) return _webViewController;
    final tools = _visibleTools;
    if (tab - 1 < tools.length) return _toolControllers[tools[tab - 1].id];
    return null;
  }

  void _switchTab(int index) {
    setState(() => _activeTab = index);
    // Re-apply saved zoom after frame so the WebView has had a chance to settle
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _controllerForTab(index)
          ?.evaluateJavascript(source: _zoomJS(_zoomFor(_activeToolId)));
    });
    _registerFeatures();
  }

  // ── AFK Timer ─────────────────────────────────────────────────────────────

  void _onGameTouch() {
    if (!_afkSettings.enabled) return;
    _resetAfkTimer();
  }

  void _resetAfkTimer() {
    _afkTimer?.cancel();
    _afkAlerted = false;
    if (mounted) setState(() => _afkRemaining = _afkSettings.durationSeconds);
    debugPrint('AFK timer reset → ${_afkSettings.durationSeconds}s  threshold=${_afkSettings.thresholdSeconds}s');

    _afkTimer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted) { t.cancel(); return; }

      setState(() => _afkRemaining--);

      debugPrint('AFK tick: $_afkRemaining  alerted=$_afkAlerted');

      if (!_afkAlerted && _afkRemaining <= _afkSettings.thresholdSeconds) {
        _afkAlerted = true;
        debugPrint('AFK ALERT FIRING — sound=${_afkSettings.soundEnabled}  vib=${_afkSettings.vibrationEnabled}');
        _triggerAfkAlert();
      }
      // Timer intentionally never cancelled — continues into negative territory
      // so the badge turns blue and shows -MM:SS until user touches the screen.
    });
  }

  Future<void> _triggerAfkAlert() async {
    debugPrint('_triggerAfkAlert() entered');

    if (_afkSettings.soundEnabled) {
      try {
        await _audioPlayer.resume();
        debugPrint('AFK sound resume() OK');
      } catch (e) {
        debugPrint('AFK sound error: $e');
        try {
          await _audioPlayer.play(AssetSource('sounds/afk_alert.mp3'));
          debugPrint('AFK sound fallback play() OK');
        } catch (e2) {
          debugPrint('AFK sound fallback error: $e2');
        }
      }
    }

    if (_afkSettings.vibrationEnabled) {
      try {
        final hasVibrator = await Vibration.hasVibrator() ?? false;
        if (hasVibrator) {
          await Vibration.vibrate(
            pattern    : [0, 400, 150, 400, 150, 400],
            intensities: [0, 255, 0, 255, 0, 255],
          );
          debugPrint('AFK vibration fired');
        } else {
          debugPrint('AFK vibration: no vibrator found on device');
        }
      } catch (e) {
        debugPrint('AFK vibration error: $e');
      }
    }

    debugPrint('_triggerAfkAlert() complete');
  }

  // ── Ping ──────────────────────────────────────────────────────────────────

  void _startPing() {
    _measurePing();
    _pingTimer = Timer.periodic(const Duration(seconds: 5), (_) => _measurePing());
  }

  Future<void> _measurePing() async {
    try {
      final sw     = Stopwatch()..start();
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 4);
      final req = await client.headUrl(Uri.parse(_pingHost));
      final res = await req.close();
      await res.drain<void>();
      sw.stop();
      client.close(force: false);
      if (mounted) setState(() => _pingMs = sw.elapsedMilliseconds);
    } catch (_) {
      if (mounted) setState(() => _pingMs = null);
    }
  }

  Color _pingColor(int ms) {
    if (ms <= 80)  return const Color(0xFF44CC44);
    if (ms <= 150) return const Color(0xFFCCAA00);
    return const Color(0xFFCC0000);
  }

  // ── WebView helpers ───────────────────────────────────────────────────────

  Future<void> _applyFullscreen(InAppWebViewController ctrl, int gen) async {
    const pollInterval = Duration(milliseconds: 400);
    const maxAttempts  = 30;

    for (int i = 0; i < maxAttempts; i++) {
      if (!mounted || _loadGen != gen) return;
      await ctrl.evaluateJavascript(source: _fullscreenJS);
      await Future.delayed(pollInterval);
      if (!mounted || _loadGen != gen) return;

      final ready = await ctrl.evaluateJavascript(source: 'window._lkReady === true;');
      if (ready == true || ready == 'true') {
        await ctrl.evaluateJavascript(source: _zoomJS(_zoomFor('game')));
        if (mounted && _loadGen == gen) setState(() => _pageLoading = false);
        return;
      }
    }
    await ctrl.evaluateJavascript(source: _zoomJS(_zoomFor('game')));
    if (mounted && _loadGen == gen) setState(() => _pageLoading = false);
  }

  // ── Screenshot ────────────────────────────────────────────────────────────

  Future<void> _takeScreenshot() async {
    try {
      setState(() => _screenshotFlash = true);
      await Future.delayed(const Duration(milliseconds: 120));
      setState(() => _screenshotFlash = false);

      final ctrl = _webViewController;
      if (ctrl == null) return;
      // The game canvas first (works on both servers, full resolution);
      // the WebView capture only if the game frame doesn't answer.
      Uint8List? screenshot = await _captureGameCanvas(ctrl);
      screenshot ??= await ctrl.takeScreenshot();
      if (screenshot == null || !mounted) return;

      final timestamp = DateTime.now().millisecondsSinceEpoch;
      await Gal.putImageBytes(screenshot, name: 'lostkit_$timestamp');

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('📸 Screenshot saved to gallery',
                style: TextStyle(fontFamily: 'RuneScape', fontSize: 12, color: Colors.white)),
            backgroundColor: Color(0xFF1A1A1A),
            duration: Duration(seconds: 2),
            behavior: SnackBarBehavior.floating,
            margin: EdgeInsets.only(bottom: 20, left: 16, right: 16),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.zero),
          ),
        );
      }
    } catch (e) {
      debugPrint('Screenshot error: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('⚠ Screenshot failed',
                style: TextStyle(fontFamily: 'RuneScape', fontSize: 12, color: Colors.white)),
            backgroundColor: Color(0xFF8B0000),
            duration: Duration(seconds: 2),
            behavior: SnackBarBehavior.floating,
            margin: EdgeInsets.only(bottom: 20, left: 16, right: 16),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.zero),
          ),
        );
      }
    }
  }

  Future<Uint8List?> _captureGameCanvas(InAppWebViewController ctrl) async {
    try {
      final res = await ctrl.callAsyncJavaScript(functionBody: _requestShotJS);
      final value = res?.value;
      if (res?.error != null || value is! String) return null;
      const prefix = 'data:image/png;base64,';
      if (!value.startsWith(prefix)) return null;
      return base64Decode(value.substring(prefix.length));
    } catch (e) {
      debugPrint('Canvas screenshot failed: $e');
      return null;
    }
  }

  // ── Tool WebView builder ────────────────────────────────────────────────────

  Widget _buildToolWebView(ToolDef tool) {
    return InAppWebView(
      key: ValueKey('tool_${tool.id}'),
      initialUrlRequest: URLRequest(url: WebUri(tool.url)),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled         : true,
        useHybridComposition      : true,
        supportZoom               : !tool.pinch, // pinch tools use our JS instead
        builtInZoomControls       : false,
        displayZoomControls       : false,
        horizontalScrollBarEnabled: false,
        verticalScrollBarEnabled  : false,
      ),
      onWebViewCreated: (c) => _toolControllers[tool.id] = c,
      onLoadStart: (c, _) {
        if (mounted) setState(() => _toolLoading[tool.id] = true);
      },
      onLoadStop: (c, _) {
        if (mounted) setState(() => _toolLoading[tool.id] = false);
        c.evaluateJavascript(source: _zoomJS(_zoomFor(tool.id)));
        if (tool.pinch) c.evaluateJavascript(source: _pinchToWheelJS);
      },
      onReceivedError: (c, _, __) {
        if (mounted) setState(() => _toolLoading[tool.id] = false);
      },
    );
  }

  // ── Build ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final tools = _visibleTools;
    return Scaffold(
      key: _scaffoldKey,
      resizeToAvoidBottomInset: true,
      drawerScrimColor: Colors.transparent,
      drawer: const SidePanelDrawer(),
      body: Stack(
        children: [

          // ── All tabs always mounted — game runs in background ──────
          IndexedStack(
            index: _activeTab.clamp(0, tools.length),
            children: [

              // ── Tab 0: Game ────────────────────────────────────────
              Listener(
                behavior: HitTestBehavior.translucent,
                onPointerDown: (_) => _onGameTouch(),
                child: !_prefsLoaded ? const ColoredBox(color: Colors.black) : InAppWebView(
                  initialUrlRequest: URLRequest(url: WebUri(_currentUrl)),
                  initialUserScripts: UnmodifiableListView([
                    UserScript(
                      source            : _shotListenerJS,
                      injectionTime     : UserScriptInjectionTime.AT_DOCUMENT_START,
                      forMainFrameOnly  : false,
                      allowedOriginRules: {'https://*.lostcity.rs'},
                    ),
                  ]),
                  initialSettings: InAppWebViewSettings(
                    javaScriptEnabled               : true,
                    mediaPlaybackRequiresUserGesture: false,
                    allowsInlineMediaPlayback       : true,
                    useHybridComposition            : true,
                    supportZoom                     : false,
                    builtInZoomControls             : false,
                    displayZoomControls             : false,
                    horizontalScrollBarEnabled      : false,
                    verticalScrollBarEnabled        : false,
                    userAgent: 'Mozilla/5.0 (Linux; Android 11; Mobile) LostHQClient/1.0',
                  ),
                  onWebViewCreated: (c) => _webViewController = c,
                  onLoadStart: (c, url) {
                    _loadGen++;
                    c.evaluateJavascript(source: 'window._lkReady = false;');
                    if (mounted) setState(() => _pageLoading = true);
                  },
                  onLoadStop: (c, url) async {
                    final gen = _loadGen;
                    await _applyFullscreen(c, gen);
                  },
                  onReceivedError: (c, request, error) {
                    debugPrint('WebView error: ${error.description}');
                    if (mounted) setState(() => _pageLoading = false);
                  },
                ),
              ),

              // ── Tabs 1..N: web tools (data-driven) ─────────────────
              for (final tool in tools) _buildToolWebView(tool),
            ],
          ),

          // ── Game loading overlay (tab 0 only) ─────────────────────
          if (_pageLoading && _activeTab == 0)
            _GameLoadingOverlay(
              worldLabel: _prefsLoaded ? '$_currentWorldLabel \u00B7 ${_currentEra.id}' : '',
            ),

          // ── Screenshot flash overlay ───────────────────────────────
          if (_screenshotFlash)
            IgnorePointer(child: Container(color: Colors.white.withOpacity(0.5))),

          // ── Left column: hamburger → toggle → tabs ─────────────────
          Positioned(
            top: 0, left: 0,
            child: SafeArea(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [

                  // Hamburger + ping on the same row
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      GestureDetector(
                        onTap: _openPanel,
                        child: _FloatButton(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: List.generate(3, (_) => Container(
                              margin: const EdgeInsets.symmetric(vertical: 2),
                              width: 16, height: 2,
                              color: const Color(0xFFC8A450),
                            )),
                          ),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                        color: const Color(0xAA000000),
                        height: 34,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 5, height: 5,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: _pingMs != null
                                    ? _pingColor(_pingMs!)
                                    : const Color(0xFF444444),
                              ),
                            ),
                            const SizedBox(width: 4),
                            Text(
                              _pingMs != null ? '${_pingMs}ms' : '---',
                              style: TextStyle(
                                fontFamily: 'RuneScape',
                                fontSize  : 9,
                                color     : _pingMs != null
                                    ? _pingColor(_pingMs!)
                                    : const Color(0xFF555555),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),

                  // Toggle chevron — collapses / expands tab list
                  GestureDetector(
                    onTap: () => setState(() => _tabsVisible = !_tabsVisible),
                    child: Container(
                      width: 34, height: 18,
                      decoration: const BoxDecoration(
                        color: Color(0xAA000000),
                        border: Border(
                          left  : BorderSide(color: Color(0x338B6914)),
                          right : BorderSide(color: Color(0x338B6914)),
                          bottom: BorderSide(color: Color(0x338B6914)),
                        ),
                      ),
                      child: Center(
                        child: AnimatedRotation(
                          turns: _tabsVisible ? 0.0 : 0.5,
                          duration: const Duration(milliseconds: 220),
                          child: const Icon(
                            Icons.keyboard_arrow_up,
                            color: Color(0xFF8B6914),
                            size: 14,
                          ),
                        ),
                      ),
                    ),
                  ),

                  // Animated tab list
                  AnimatedSize(
                    duration: const Duration(milliseconds: 220),
                    curve: Curves.easeInOut,
                    alignment: Alignment.topLeft,
                    child: _tabsVisible
                        ? ConstrainedBox(
                            constraints: const BoxConstraints(maxHeight: 320),
                            child: SingleChildScrollView(
                              physics: const BouncingScrollPhysics(),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const SizedBox(height: 2),

                                  _TabChip(
                                    label : _currentWorldLabel,
                                    era   : _currentEra,
                                    icon  : Icons.sports_esports,
                                    active: _activeTab == 0,
                                    onTap : () => _switchTab(0),
                                  ),

                                  // Data-driven tool buttons
                                  for (int i = 0; i < tools.length; i++) ...[
                                    const SizedBox(height: 2),
                                    _IconTabBtn(
                                      asset  : tools[i].iconAsset,
                                      active : _activeTab == i + 1,
                                      loading: (_toolLoading[tools[i].id] ?? false) &&
                                          _activeTab == i + 1,
                                      onTap  : () => _switchTab(i + 1),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          )
                        : const SizedBox.shrink(),
                  ),
                ],
              ),
            ),
          ),

          // ── Right column: toggle → screenshot → mute → AFK badge ──
          Positioned(
            top: 0, right: 6,
            child: SafeArea(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                mainAxisSize: MainAxisSize.min,
                children: [

                  // Toggle chevron (mirrors left side)
                  GestureDetector(
                    onTap: () => setState(() => _rightVisible = !_rightVisible),
                    child: Container(
                      width: 34, height: 18,
                      decoration: const BoxDecoration(
                        color: Color(0xAA000000),
                        border: Border(
                          left  : BorderSide(color: Color(0x338B6914)),
                          right : BorderSide(color: Color(0x338B6914)),
                          bottom: BorderSide(color: Color(0x338B6914)),
                        ),
                      ),
                      child: Center(
                        child: AnimatedRotation(
                          turns: _rightVisible ? 0.0 : 0.5,
                          duration: const Duration(milliseconds: 220),
                          child: const Icon(
                            Icons.keyboard_arrow_up,
                            color: Color(0xFF8B6914),
                            size: 14,
                          ),
                        ),
                      ),
                    ),
                  ),

                  // Animated button list
                  AnimatedSize(
                    duration: const Duration(milliseconds: 220),
                    curve: Curves.easeInOut,
                    alignment: Alignment.topRight,
                    child: _rightVisible
                        ? Column(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const SizedBox(height: 2),

                              // Screenshot
                              GestureDetector(
                                onTap: _takeScreenshot,
                                child: _FloatButton(
                                  child: Image.asset(
                                    'assets/capture.png',
                                    width: 20, height: 20,
                                    errorBuilder: (_, __, ___) => const Icon(
                                        Icons.camera_alt,
                                        color: Color(0xFFC8A450), size: 18),
                                  ),
                                ),
                              ),

                              // AFK badge (game tab only, when enabled)
                              if (_afkSettings.enabled && _activeTab == 0) ...[
                                const SizedBox(height: 2),
                                _AfkBadge(
                                  remaining       : _afkRemaining,
                                  thresholdSeconds: _afkSettings.thresholdSeconds,
                                ),
                              ],
                            ],
                          )
                        : const SizedBox.shrink(),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ── Game loading overlay ───────────────────────────────────────────────────────

class _GameLoadingOverlay extends StatelessWidget {
  final String worldLabel;
  const _GameLoadingOverlay({required this.worldLabel});

  @override
  Widget build(BuildContext context) {
    return Container(
      // Subtle radial vignette over black so it doesn't look flat/naked.
      decoration: const BoxDecoration(
        gradient: RadialGradient(
          radius: 0.9,
          colors: [Color(0xFF161208), Color(0xFF000000)],
        ),
      ),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Image.asset(
              'assets/losthqlogo.png',
              width: 150,
              height: 75,
              fit: BoxFit.contain,
              errorBuilder: (_, __, ___) => const Text(
                'LostHQ',
                style: TextStyle(
                  fontFamily: 'RuneScape',
                  fontSize: 28,
                  color: Color(0xFFC8A450),
                  letterSpacing: 4,
                ),
              ),
            ),
            const SizedBox(height: 22),
            const SizedBox(
              width: 30,
              height: 30,
              child: CircularProgressIndicator(
                color: Color(0xFFCC0000),
                strokeWidth: 2.5,
              ),
            ),
            const SizedBox(height: 18),
            const Text(
              'Loading game...',
              style: TextStyle(
                fontFamily: 'RuneScape',
                color: Color(0xFFC8A450),
                fontSize: 14,
                letterSpacing: 1,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              worldLabel,
              style: const TextStyle(
                fontFamily: 'RuneScape',
                color: Color(0xFF666666),
                fontSize: 11,
                letterSpacing: 1,
              ),
            ),
            const SizedBox(height: 18),
            // Thin red progress bar to echo the splash screen.
            Container(
              width: 180,
              height: 4,
              color: const Color(0xFF1A0000),
              child: const LinearProgressIndicator(
                backgroundColor: Color(0xFF1A0000),
                valueColor:
                    AlwaysStoppedAnimation<Color>(Color(0xFFCC0000)),
                minHeight: 4,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ── AFK countdown badge ───────────────────────────────────────────────────────

class _AfkBadge extends StatelessWidget {
  final int remaining;
  final int thresholdSeconds;

  const _AfkBadge({
    required this.remaining,
    required this.thresholdSeconds,
  });

  Color get _color {
    if (remaining < 0)                       return const Color(0xFF4499FF);
    if (remaining <= thresholdSeconds)       return const Color(0xFFCC0000);
    if (remaining <= thresholdSeconds + 10)  return const Color(0xFFCCAA00);
    return const Color(0xFF44CC44);
  }

  String get _label {
    if (remaining >= 0) {
      final m = remaining ~/ 60;
      final s = remaining % 60;
      return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    } else {
      final abs = remaining.abs();
      final m   = abs ~/ 60;
      final s   = abs % 60;
      return '-${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    }
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color : const Color(0xCC000000),
        border: Border.all(color: _color.withOpacity(0.6), width: 1.5),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'AFK',
            style: TextStyle(
              fontFamily   : 'RuneScape',
              fontSize     : 9,
              color        : _color.withOpacity(0.8),
              letterSpacing: 2,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            _label,
            style: TextStyle(
              fontFamily : 'RuneScape',
              fontSize   : 18,
              fontWeight : FontWeight.bold,
              color      : _color,
            ),
          ),
        ],
      ),
    );
  }
}

// ── Tab chip ──────────────────────────────────────────────────────────────────

class _TabChip extends StatelessWidget {
  final String    label;
  final Era?      era;
  final IconData  icon;
  final bool      active;
  final bool      loading;
  final VoidCallback onTap;

  const _TabChip({
    required this.label,
    required this.icon,
    required this.active,
    required this.onTap,
    this.era,
    this.loading = false,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        decoration: BoxDecoration(
          color: active ? const Color(0xCC000000) : const Color(0x88000000),
          border: Border.all(
            color: active ? const Color(0xFFCC0000) : const Color(0x44888888),
            width: active ? 1.5 : 1,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            loading
                ? const SizedBox(
                    width: 10, height: 10,
                    child: CircularProgressIndicator(
                        color: Color(0xFFC8A450), strokeWidth: 1.5),
                  )
                : Icon(icon,
                    size : 11,
                    color: active
                        ? const Color(0xFFC8A450)
                        : const Color(0xFF666666)),
            const SizedBox(width: 5),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 80),
              child: Text(
                label,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: 'RuneScape',
                  fontSize  : 10,
                  color     : active
                      ? const Color(0xFFC8A450)
                      : const Color(0xFF666666),
                  fontWeight: active ? FontWeight.bold : FontWeight.normal,
                ),
              ),
            ),
            // Which server this is, at a glance: "05" or "04".
            if (era != null) ...[
              const SizedBox(width: 4),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
                decoration: BoxDecoration(
                  color: era!.color.withOpacity(active ? 0.25 : 0.12),
                  border: Border.all(color: era!.color.withOpacity(active ? 0.9 : 0.4)),
                ),
                child: Text(
                  era!.short,
                  style: TextStyle(
                    fontFamily: 'RuneScape',
                    fontSize  : 9,
                    fontWeight: FontWeight.bold,
                    color     : era!.color.withOpacity(active ? 1.0 : 0.6),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

// ── Icon-only tab button (34×34, asset image) ─────────────────────────────────

class _IconTabBtn extends StatelessWidget {
  final String       asset;
  final bool         active;
  final bool         loading;
  final VoidCallback onTap;

  const _IconTabBtn({
    required this.asset,
    required this.active,
    required this.onTap,
    this.loading = false,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 34, height: 34,
        decoration: BoxDecoration(
          color: active ? const Color(0xCC000000) : const Color(0x88000000),
          border: Border.all(
            color: active ? const Color(0xFFCC0000) : const Color(0x44888888),
            width: active ? 1.5 : 1.0,
          ),
        ),
        child: Center(
          child: loading
              ? const SizedBox(
                  width: 14, height: 14,
                  child: CircularProgressIndicator(
                      color: Color(0xFFC8A450), strokeWidth: 1.5),
                )
              : Image.asset(
                  asset,
                  width : 22,
                  height: 22,
                  // Dim inactive, full brightness active
                  color : active ? null : const Color(0x88FFFFFF),
                  colorBlendMode: BlendMode.modulate,
                  errorBuilder: (_, __, ___) => Icon(
                    Icons.web,
                    size : 16,
                    color: active
                        ? const Color(0xFFC8A450)
                        : const Color(0xFF666666),
                  ),
                ),
        ),
      ),
    );
  }
}

// ── Float button ──────────────────────────────────────────────────────────────

class _FloatButton extends StatelessWidget {
  final Widget child;
  const _FloatButton({required this.child});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 34, height: 34,
      decoration: BoxDecoration(
        color : const Color(0xBB000000),
        border: Border.all(color: const Color(0x558B6914)),
      ),
      child: Center(child: child),
    );
  }
}
