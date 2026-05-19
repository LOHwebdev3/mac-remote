import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/status.dart' as ws_status;
import 'package:web_socket_channel/web_socket_channel.dart';

const int kPort = 8765;
const String kDefaultHost = '127.0.0.1';
const String kHostKey = '@mac-remote/host';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setPreferredOrientations([
    DeviceOrientation.portraitUp,
    DeviceOrientation.portraitDown,
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ]);
  runApp(const MacRemoteApp());
}

class MacRemoteApp extends StatelessWidget {
  const MacRemoteApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Mac Remote',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFF0B0B0D),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF007AFF),
          surface: Color(0xFF17171A),
        ),
        sliderTheme: const SliderThemeData(
          activeTrackColor: Color(0xFF34C759),
          inactiveTrackColor: Color(0xFF444444),
          thumbColor: Colors.white,
          overlayColor: Color(0x3334C759),
          trackHeight: 4,
        ),
      ),
      home: const HomePage(),
    );
  }
}

enum ConnStatus { disconnected, connecting, connected, error }

class Shortcut {
  const Shortcut({required this.id, required this.label, this.icon});
  final String id;
  final String label;
  final String? icon;

  factory Shortcut.fromJson(Map<String, dynamic> j) => Shortcut(
    id: j['id'] as String,
    label: (j['label'] as String?) ?? (j['id'] as String),
    icon: j['icon'] as String?,
  );
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final TextEditingController _hostController = TextEditingController(
    text: kDefaultHost,
  );
  ConnStatus _status = ConnStatus.disconnected;
  String _errorMsg = '';
  double _volume = 0;
  bool _muted = false;
  bool _dragging = false;

  List<Shortcut> _shortcuts = [];
  final Set<String> _runningShortcuts = {};
  String? _shortcutFlash;

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _sub;

  static const Duration _sendInterval = Duration(milliseconds: 50);
  DateTime _lastVolumeSent = DateTime.fromMillisecondsSinceEpoch(0);
  int? _pendingVolume;
  int? _awaitingVolumeEcho;
  Timer? _volumeFlushTimer;
  Timer? _flashTimer;

  @override
  void initState() {
    super.initState();
    _bootstrap();
  }

  Future<void> _bootstrap() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(kHostKey);
    if (saved != null && saved.isNotEmpty) {
      _hostController.text = saved;
    }
    await _connect();
  }

  Future<void> _connect() async {
    final host = _hostController.text.trim().isEmpty
        ? kDefaultHost
        : _hostController.text.trim();
    await _closeChannel();
    setState(() {
      _status = ConnStatus.connecting;
      _errorMsg = '';
    });

    try {
      final channel = WebSocketChannel.connect(
        Uri.parse('ws://$host:$kPort'),
      );
      _channel = channel;
      await channel.ready;
      if (!mounted) return;
      setState(() => _status = ConnStatus.connected);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(kHostKey, host);
      _send({'type': 'get_state'});
      _send({'type': 'get_shortcuts'});

      _sub = channel.stream.listen(
        _onMessage,
        onError: (Object _) {
          if (!mounted) return;
          setState(() {
            _status = ConnStatus.error;
            _errorMsg = 'Connection error';
          });
        },
        onDone: () {
          if (!mounted) return;
          setState(() {
            if (_status != ConnStatus.error) {
              _status = ConnStatus.disconnected;
            }
          });
        },
        cancelOnError: true,
      );
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _status = ConnStatus.error;
        _errorMsg = 'Connection error';
      });
    }
  }

  void _onMessage(dynamic raw) {
    try {
      final data = jsonDecode(raw as String) as Map<String, dynamic>;
      switch (data['type']) {
        case 'state':
          final serverVol = (data['volume'] as num).toInt();
          final muted = data['muted'] as bool;
          setState(() {
            _muted = muted;
            if (_dragging) return;
            if (_awaitingVolumeEcho == null) {
              _volume = serverVol.toDouble();
            } else if (serverVol == _awaitingVolumeEcho) {
              _awaitingVolumeEcho = null;
              _volume = serverVol.toDouble();
            }
          });
          break;
        case 'shortcuts':
          final items = (data['items'] as List)
              .cast<Map<String, dynamic>>()
              .map(Shortcut.fromJson)
              .toList();
          setState(() => _shortcuts = items);
          break;
        case 'shortcut_result':
          final id = data['id'] as String?;
          if (id == null) break;
          setState(() => _runningShortcuts.remove(id));
          final ok = data['ok'] == true;
          _flash(
            ok
                ? '${_labelFor(id)} ✓'
                : '${_labelFor(id)} — ${data['error'] ?? 'failed'}',
          );
          break;
      }
    } catch (_) {}
  }

  String _labelFor(String id) {
    for (final s in _shortcuts) {
      if (s.id == id) return s.label;
    }
    return id;
  }

  void _flash(String msg) {
    setState(() => _shortcutFlash = msg);
    _flashTimer?.cancel();
    _flashTimer = Timer(const Duration(seconds: 2), () {
      if (!mounted) return;
      setState(() => _shortcutFlash = null);
    });
  }

  void _runShortcut(Shortcut s) {
    if (_status != ConnStatus.connected) return;
    setState(() => _runningShortcuts.add(s.id));
    _send({'type': 'run_shortcut', 'id': s.id});
  }

  void _send(Map<String, dynamic> payload) {
    final ch = _channel;
    if (ch == null) return;
    try {
      ch.sink.add(jsonEncode(payload));
    } catch (_) {}
  }

  Future<void> _closeChannel() async {
    await _sub?.cancel();
    _sub = null;
    await _channel?.sink.close(ws_status.normalClosure);
    _channel = null;
  }

  void _sendVolumeThrottled(int value) {
    _pendingVolume = value;
    final now = DateTime.now();
    final elapsed = now.difference(_lastVolumeSent);
    if (elapsed >= _sendInterval) {
      _flushVolume();
    } else {
      _volumeFlushTimer ??= Timer(_sendInterval - elapsed, _flushVolume);
    }
  }

  void _flushVolume() {
    _volumeFlushTimer?.cancel();
    _volumeFlushTimer = null;
    final v = _pendingVolume;
    if (v == null) return;
    _pendingVolume = null;
    _lastVolumeSent = DateTime.now();
    _awaitingVolumeEcho = v;
    _send({'type': 'set_volume', 'value': v});
  }

  void _onSlide(double v) {
    setState(() {
      _dragging = true;
      _volume = v;
    });
    _sendVolumeThrottled(v.round());
  }

  void _onSlideComplete(double v) {
    setState(() {
      _dragging = false;
      _volume = v;
    });
    _pendingVolume = v.round();
    _flushVolume();
  }

  void _toggleMute(bool next) {
    setState(() => _muted = next);
    _send({'type': 'set_muted', 'value': next});
  }

  @override
  void dispose() {
    _volumeFlushTimer?.cancel();
    _flashTimer?.cancel();
    _closeChannel();
    _hostController.dispose();
    super.dispose();
  }

  Color get _dotColor {
    switch (_status) {
      case ConnStatus.disconnected:
        return const Color(0xFF888888);
      case ConnStatus.connecting:
        return const Color(0xFFF5A623);
      case ConnStatus.connected:
        return const Color(0xFF34C759);
      case ConnStatus.error:
        return const Color(0xFFFF3B30);
    }
  }

  String get _statusLabel {
    switch (_status) {
      case ConnStatus.disconnected:
        return 'disconnected';
      case ConnStatus.connecting:
        return 'connecting';
      case ConnStatus.connected:
        return 'connected';
      case ConnStatus.error:
        return 'error';
    }
  }

  @override
  Widget build(BuildContext context) {
    final isConnected = _status == ConnStatus.connected;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        body: SafeArea(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 20, 20, 8),
                child: Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'Mac Remote',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 24,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    Container(
                      width: 10,
                      height: 10,
                      margin: const EdgeInsets.only(right: 8),
                      decoration: BoxDecoration(
                        color: _dotColor,
                        shape: BoxShape.circle,
                      ),
                    ),
                    Text(
                      _statusLabel,
                      style: const TextStyle(color: Color(0xFFAAAAAA)),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _volumeCard(isConnected),
                      const SizedBox(height: 18),
                      _shortcutsSection(isConnected),
                      if (!isConnected) ...[
                        const SizedBox(height: 18),
                        _reconnectButton(),
                      ],
                    ],
                  ),
                ),
              ),
              if (_shortcutFlash != null)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 8,
                  ),
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFF17171A),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0xFF2A2A2E)),
                    ),
                    child: Text(
                      _shortcutFlash!,
                      style: const TextStyle(color: Color(0xFFDDDDDD)),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _volumeCard(bool isConnected) {
    return Opacity(
      opacity: isConnected ? 1.0 : 0.5,
      child: _Card(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                const _Label('Volume'),
                Text(
                  '${_volume.round()}',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 22,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
            Slider(
              min: 0,
              max: 100,
              divisions: 100,
              value: _volume.clamp(0, 100),
              onChanged: isConnected ? _onSlide : null,
              onChangeEnd: isConnected ? _onSlideComplete : null,
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const _Label('Mute'),
                Switch(
                  value: _muted,
                  onChanged: isConnected ? _toggleMute : null,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _shortcutsSection(bool isConnected) {
    if (!isConnected) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 24),
        child: Text(
          'Connect to load shortcuts.',
          style: TextStyle(color: Color(0xFF888888)),
          textAlign: TextAlign.center,
        ),
      );
    }
    if (_shortcuts.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 24),
        child: Text(
          'No shortcuts configured.\nEdit on http://127.0.0.1:8766/',
          style: TextStyle(color: Color(0xFF888888)),
          textAlign: TextAlign.center,
        ),
      );
    }
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 140,
        mainAxisSpacing: 12,
        crossAxisSpacing: 12,
        childAspectRatio: 1,
      ),
      itemCount: _shortcuts.length,
      itemBuilder: (context, i) {
        final s = _shortcuts[i];
        final running = _runningShortcuts.contains(s.id);
        return _ShortcutTile(
          shortcut: s,
          running: running,
          onTap: () => _runShortcut(s),
        );
      },
    );
  }

  Widget _reconnectButton() {
    return _Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const _Label('Mac IP address (USB or Wi-Fi)'),
              GestureDetector(
                onTap: () {
                  _hostController.text = kDefaultHost;
                  _connect();
                },
                child: const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  child: Text(
                    'Use USB',
                    style: TextStyle(
                      color: Color(0xFF007AFF),
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          TextField(
            controller: _hostController,
            style: const TextStyle(color: Colors.white, fontSize: 16),
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            autocorrect: false,
            enableSuggestions: false,
            onSubmitted: (_) => _connect(),
            decoration: InputDecoration(
              filled: true,
              fillColor: const Color(0xFF222222),
              hintText: '192.168.1.10',
              hintStyle: const TextStyle(color: Color(0xFF666666)),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 12,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: BorderSide.none,
              ),
            ),
          ),
          const SizedBox(height: 10),
          if (_errorMsg.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                _errorMsg,
                style: const TextStyle(color: Color(0xFFFF453A)),
              ),
            ),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF007AFF),
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
                textStyle: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              onPressed: _status == ConnStatus.connecting ? null : _connect,
              child: Text(
                _status == ConnStatus.connecting ? 'Connecting…' : 'Connect',
              ),
            ),
          ),
        ],
      ),
    );
  }

}

class _ShortcutTile extends StatelessWidget {
  const _ShortcutTile({
    required this.shortcut,
    required this.running,
    required this.onTap,
  });
  final Shortcut shortcut;
  final bool running;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: const Color(0xFF17171A),
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: running ? null : onTap,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (running)
                const SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Color(0xFF34C759),
                  ),
                )
              else
                _ShortcutIcon(icon: shortcut.icon),
              const SizedBox(height: 8),
              Text(
                shortcut.label,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ShortcutIcon extends StatelessWidget {
  const _ShortcutIcon({required this.icon});
  final String? icon;

  static final Map<String, Uint8List> _cache = {};

  Uint8List? _decode(String dataUrl) {
    final cached = _cache[dataUrl];
    if (cached != null) return cached;
    final comma = dataUrl.indexOf(',');
    if (comma < 0) return null;
    try {
      final bytes = base64Decode(dataUrl.substring(comma + 1));
      _cache[dataUrl] = bytes;
      return bytes;
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final v = icon;
    if (v != null && v.startsWith('data:image/')) {
      final bytes = _decode(v);
      if (bytes != null) {
        return Image.memory(
          bytes,
          width: 36,
          height: 36,
          fit: BoxFit.contain,
          gaplessPlayback: true,
          filterQuality: FilterQuality.medium,
        );
      }
    }
    if (v != null && v.isNotEmpty) {
      return Text(v, style: const TextStyle(fontSize: 30, height: 1.0));
    }
    return const Icon(Icons.bolt, color: Color(0xFF8AB4FF), size: 28);
  }
}

class _Card extends StatelessWidget {
  const _Card({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF17171A),
        borderRadius: BorderRadius.circular(14),
      ),
      padding: const EdgeInsets.all(18),
      child: child,
    );
  }
}

class _Label extends StatelessWidget {
  const _Label(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: const TextStyle(color: Color(0xFFAAAAAA), fontSize: 14),
    );
  }
}

