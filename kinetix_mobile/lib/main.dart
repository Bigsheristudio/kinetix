import 'dart:convert';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    systemNavigationBarColor: Color(0xFF09090B),
    systemNavigationBarIconBrightness: Brightness.light,
  ));
  runApp(const KinetixApp());
}

enum WorkspaceMode { trackpadOnly, liveScreen }

enum InputInteractionMode { trackpadOverlay, directTouch }

enum QualityPreset {
  autoGcc('Auto (GCC)', '500K-15M • 20Hz'),
  ultra444('Ultra 4:4:4', 'Native • 60fps • 20M'),
  maxSpeed120('Max 120 FPS', '75% • Zero B-Frame'),
  dataSaver('Data Saver', '50% • 30fps • ~650K');

  final String label;
  final String subtitle;
  const QualityPreset(this.label, this.subtitle);

  String get wireName {
    switch (this) {
      case QualityPreset.autoGcc:
        return 'auto_gcc';
      case QualityPreset.ultra444:
        return 'ultra_quality444';
      case QualityPreset.maxSpeed120:
        return 'max_speed120';
      case QualityPreset.dataSaver:
        return 'data_saver';
    }
  }
}

class HostDevice {
  final String id;
  final String name;
  final String address;
  final bool online;
  final String macAddress;

  const HostDevice({
    required this.id,
    required this.name,
    required this.address,
    required this.online,
    required this.macAddress,
  });
}

class KinetixApp extends StatelessWidget {
  const KinetixApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Kinetix',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFF09090B),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF38BDF8),
          secondary: Color(0xFF22D3EE),
          surface: Color(0xFF111115),
        ),
        useMaterial3: true,
      ),
      home: const KinetixWorkspacePage(),
    );
  }
}

class KinetixWorkspacePage extends StatefulWidget {
  const KinetixWorkspacePage({super.key});

  @override
  State<KinetixWorkspacePage> createState() => _KinetixWorkspacePageState();
}

class _KinetixWorkspacePageState extends State<KinetixWorkspacePage> {
  static const Color _oledBg = Color(0xFF09090B);
  static const Color _accentSky = Color(0xFF38BDF8);
  static const Color _glassFill = Color(0xCC14141A);
  static const Color _glassBorder = Color(0x26FFFFFF);

  final RTCVideoRenderer _remoteRenderer = RTCVideoRenderer();
  RTCPeerConnection? _peerConnection;
  RTCDataChannel? _inputChannel;

  WorkspaceMode _workspaceMode = WorkspaceMode.trackpadOnly;
  InputInteractionMode _interactionMode = InputInteractionMode.trackpadOverlay;
  QualityPreset _preset = QualityPreset.autoGcc;

  bool _connected = false;
  bool _mediaBarExpanded = true;
  bool _privacyScreenOn = false;
  bool _muted = false;
  bool _playing = true;
  bool _hasCustomIcon = false;
  String _activeDisplay = 'DISPLAY1';
  double _sensitivity = 1.35;
  double _mediaProgress = 0.42;
  final String _nowPlayingTitle = 'Kinetix Media Stream';
  final String _nowPlayingArtist = 'Windows Host • Now Playing';

  final TextEditingController _deviceIdController = TextEditingController(text: '482910734');
  final TextEditingController _clipboardController = TextEditingController();

  final List<HostDevice> _addressBook = const [
    HostDevice(
      id: '482910734',
      name: 'Kinetix-Desktop',
      address: '192.168.1.50:39821',
      online: true,
      macAddress: 'D8:5E:D3:11:9A:02',
    ),
    HostDevice(
      id: '719204518',
      name: 'Kinetix-Workstation',
      address: '192.168.1.88:39821',
      online: false,
      macAddress: 'A4:AE:12:88:4C:19',
    ),
  ];

  Offset? _lastFocalPoint;
  int _lastPointerCount = 0;

  @override
  void initState() {
    super.initState();
    _checkCustomIconAsset();
    _initWebRtc();
    WakelockPlus.enable();
  }

  Future<void> _checkCustomIconAsset() async {
    try {
      await rootBundle.load('assets/icons/app_icon.png');
      if (!mounted) return;
      setState(() => _hasCustomIcon = true);
    } catch (_) {
      if (!mounted) return;
      setState(() => _hasCustomIcon = false);
    }
  }

  @override
  void dispose() {
    _remoteRenderer.dispose();
    _inputChannel?.close();
    _peerConnection?.close();
    _deviceIdController.dispose();
    _clipboardController.dispose();
    WakelockPlus.disable();
    super.dispose();
  }

  Future<void> _initWebRtc() async {
    await _remoteRenderer.initialize();

    final pc = await createPeerConnection({
      'iceServers': [
        {'urls': 'stun:stun.l.google.com:19302'},
      ],
      'sdpSemantics': 'unified-plan',
    });

    pc.onTrack = (RTCTrackEvent event) {
      if (event.track.kind == 'video' && event.streams.isNotEmpty) {
        if (!mounted) return;
        setState(() {
          _remoteRenderer.srcObject = event.streams.first;
        });
      }
    };

    pc.onConnectionState = (RTCPeerConnectionState state) {
      if (!mounted) return;
      setState(() {
        _connected = state == RTCPeerConnectionState.RTCPeerConnectionStateConnected;
      });
    };

    final dcInit = RTCDataChannelInit()
      ..ordered = false
      ..maxRetransmits = 0;
    final dc = await pc.createDataChannel('input', dcInit);
    dc.onDataChannelState = (RTCDataChannelState state) {
      if (state == RTCDataChannelState.RTCDataChannelOpen) {
        if (!mounted) return;
        setState(() => _connected = true);
      }
    };

    if (!mounted) return;
    setState(() {
      _peerConnection = pc;
      _inputChannel = dc;
    });
  }

  void _sendInput(Map<String, dynamic> payload) {
    final dc = _inputChannel;
    if (dc == null || dc.state != RTCDataChannelState.RTCDataChannelOpen) return;
    dc.send(RTCDataChannelMessage(jsonEncode(payload)));
  }

  void _setWorkspaceMode(WorkspaceMode mode) {
    setState(() => _workspaceMode = mode);
    final videoEnabled = mode == WorkspaceMode.liveScreen;
    _sendInput({'type': 'set_video_enabled', 'enabled': videoEnabled});
    if (videoEnabled) {
      _sendInput({'type': 'request_idr'});
    }
  }

  void _selectPreset(QualityPreset preset) {
    HapticFeedback.selectionClick();
    setState(() => _preset = preset);
    _sendInput({'type': 'set_preset', 'preset': preset.wireName});
  }

  void _toggleDisplay() {
    HapticFeedback.lightImpact();
    final next = _activeDisplay == 'DISPLAY1' ? 'DISPLAY2' : 'DISPLAY1';
    setState(() => _activeDisplay = next);
    _sendInput({'type': 'switch_display', 'display': next});
  }

  void _togglePrivacyScreen() {
    HapticFeedback.mediumImpact();
    final next = !_privacyScreenOn;
    setState(() => _privacyScreenOn = next);
    _sendInput({'type': 'toggle_privacy_screen', 'enabled': next});
  }

  void _sendWakeOnLan(HostDevice device) {
    HapticFeedback.mediumImpact();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        backgroundColor: _glassFill,
        content: Text('Wake-on-LAN packet queued for ${device.name} (${device.macAddress})'),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _oledBg,
      body: SafeArea(
        child: Column(
          children: [
            _buildTopBar(),
            if (_mediaBarExpanded) _buildMediaRemoteDeck(),
            Expanded(child: _buildMainStage()),
            _buildModifierKeyBar(),
            _buildBottomDock(),
          ],
        ),
      ),
    );
  }

  Widget _glassCard({
    required Widget child,
    EdgeInsetsGeometry padding = const EdgeInsets.all(12),
  }) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(18),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
        child: Container(
          padding: padding,
          decoration: BoxDecoration(
            color: _glassFill,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: _glassBorder),
          ),
          child: child,
        ),
      ),
    );
  }

  Widget _buildTopBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
      child: Row(
        children: [
          _glassCard(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: InkWell(
              onTap: _openDevicesSheet,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_hasCustomIcon)
                    ClipRRect(
                      borderRadius: BorderRadius.circular(5),
                      child: Image.asset(
                        'assets/icons/app_icon.png',
                        width: 18,
                        height: 18,
                        fit: BoxFit.cover,
                      ),
                    )
                  else
                    const Icon(Icons.bolt_rounded, size: 18, color: _accentSky),
                  const SizedBox(width: 6),
                  Icon(
                    Icons.circle,
                    size: 8,
                    color: _connected ? const Color(0xFF22C55E) : _accentSky,
                  ),
                  const SizedBox(width: 5),
                  Text(
                    'ID ${_deviceIdController.text}',
                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, letterSpacing: 0.4),
                  ),
                  const SizedBox(width: 3),
                  const Icon(Icons.expand_more, size: 16, color: _accentSky),
                ],
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(child: _buildPresetSelector()),
          const SizedBox(width: 8),
          _glassCard(
            padding: const EdgeInsets.all(6),
            child: InkWell(
              onTap: () => setState(() => _mediaBarExpanded = !_mediaBarExpanded),
              child: Icon(
                _mediaBarExpanded ? Icons.keyboard_arrow_up : Icons.smart_display_outlined,
                size: 20,
                color: _accentSky,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPresetSelector() {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: QualityPreset.values.map((preset) {
          final selected = _preset == preset;
          return Padding(
            padding: const EdgeInsets.only(right: 6),
            child: GestureDetector(
              onTap: () => _selectPreset(preset),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 140),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: selected ? _accentSky.withAlpha(51) : _glassFill,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: selected ? _accentSky : _glassBorder,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      preset.label,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: selected ? _accentSky : Colors.white,
                      ),
                    ),
                    Text(
                      preset.subtitle,
                      style: const TextStyle(fontSize: 9, color: Colors.white60),
                    ),
                  ],
                ),
              ),
            ),
          );
        }).toList(),
      ),
    );
  }

  Widget _buildMediaRemoteDeck() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: _glassCard(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
        child: Column(
          children: [
            Row(
              children: [
                const Icon(Icons.music_note_rounded, size: 18, color: _accentSky),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _nowPlayingTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                      ),
                      Text(
                        _nowPlayingArtist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 10, color: Colors.white60),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  icon: Icon(_muted ? Icons.volume_off : Icons.volume_up, size: 18, color: _accentSky),
                  onPressed: () {
                    setState(() => _muted = !_muted);
                    _sendInput({'type': 'media_command', 'action': 'mute_toggle'});
                  },
                ),
              ],
            ),
            SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 2.5,
                activeTrackColor: _accentSky,
                thumbColor: _accentSky,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
              ),
              child: Slider(
                value: _mediaProgress,
                onChanged: (v) {
                  setState(() => _mediaProgress = v);
                  _sendInput({'type': 'media_command', 'action': 'seek_forward10s'});
                },
              ),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                _mediaBtn(Icons.replay_10, 'seek_back10s'),
                _mediaBtn(Icons.skip_previous, 'prev_track'),
                _mediaBtn(
                  _playing ? Icons.pause_circle_filled : Icons.play_circle_filled,
                  'play_pause',
                  onTapExtra: () => setState(() => _playing = !_playing),
                ),
                _mediaBtn(Icons.skip_next, 'next_track'),
                _mediaBtn(Icons.forward_10, 'seek_forward10s'),
                _mediaBtn(Icons.volume_down, 'volume_down'),
                _mediaBtn(Icons.volume_up, 'volume_up'),
                _mediaBtn(Icons.fullscreen, 'fullscreen_toggle'),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _mediaBtn(IconData icon, String action, {VoidCallback? onTapExtra}) {
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () {
        HapticFeedback.selectionClick();
        onTapExtra?.call();
        _sendInput({'type': 'media_command', 'action': action});
      },
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: Icon(icon, size: 20, color: Colors.white.withAlpha(235)),
      ),
    );
  }

  Widget _buildMainStage() {
    if (_workspaceMode == WorkspaceMode.trackpadOnly) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
        child: Column(
          children: [
            Expanded(child: _buildGestureSurface(overlayMode: false)),
            const SizedBox(height: 8),
            SizedBox(
              height: 54,
              child: Row(
                children: [
                  Expanded(child: _mouseHardwareButton('LEFT CLICK', 'left')),
                  const SizedBox(width: 8),
                  Expanded(child: _mouseHardwareButton('RIGHT CLICK', 'right')),
                ],
              ),
            ),
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(20),
        child: Container(
          decoration: BoxDecoration(
            color: Colors.black,
            border: Border.all(color: _glassBorder),
            borderRadius: BorderRadius.circular(20),
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              return Stack(
                fit: StackFit.expand,
                children: [
                  RTCVideoView(
                    _remoteRenderer,
                    objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitContain,
                  ),
                  Positioned.fill(
                    child: _interactionMode == InputInteractionMode.trackpadOverlay
                        ? _buildGestureSurface(overlayMode: true)
                        : _buildDirectTouchSurface(constraints.maxWidth, constraints.maxHeight),
                  ),
                  Positioned(
                    top: 10,
                    right: 10,
                    child: _buildFloatingInteractionToggle(),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildFloatingInteractionToggle() {
    final isOverlay = _interactionMode == InputInteractionMode.trackpadOverlay;
    return _glassCard(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            onTap: () {
              HapticFeedback.selectionClick();
              setState(() => _interactionMode = InputInteractionMode.trackpadOverlay);
            },
            child: Text(
              'Trackpad Overlay',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: isOverlay ? _accentSky : Colors.white60,
              ),
            ),
          ),
          const SizedBox(width: 10),
          InkWell(
            onTap: () {
              HapticFeedback.selectionClick();
              setState(() => _interactionMode = InputInteractionMode.directTouch);
            },
            child: Text(
              'Direct Touch',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: !isOverlay ? _accentSky : Colors.white60,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDirectTouchSurface(double width, double height) {
    final safeW = width <= 0 ? 1.0 : width;
    final safeH = height <= 0 ? 1.0 : height;

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTapDown: (details) {
        HapticFeedback.selectionClick();
        _sendInput({
          'type': 'mouse_move_abs_norm',
          'nx': (details.localPosition.dx / safeW).clamp(0.0, 1.0),
          'ny': (details.localPosition.dy / safeH).clamp(0.0, 1.0),
        });
        _sendInput({'type': 'mouse_button', 'button': 'left', 'down': true});
        _sendInput({'type': 'mouse_button', 'button': 'left', 'down': false});
      },
      onLongPressStart: (details) {
        HapticFeedback.mediumImpact();
        _sendInput({
          'type': 'mouse_move_abs_norm',
          'nx': (details.localPosition.dx / safeW).clamp(0.0, 1.0),
          'ny': (details.localPosition.dy / safeH).clamp(0.0, 1.0),
        });
        _sendInput({'type': 'mouse_button', 'button': 'right', 'down': true});
        _sendInput({'type': 'mouse_button', 'button': 'right', 'down': false});
      },
    );
  }

  Widget _buildGestureSurface({required bool overlayMode}) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        HapticFeedback.selectionClick();
        _sendInput({'type': 'mouse_button', 'button': 'left', 'down': true});
        _sendInput({'type': 'mouse_button', 'button': 'left', 'down': false});
      },
      onScaleStart: (details) {
        _lastFocalPoint = details.focalPoint;
        _lastPointerCount = details.pointerCount;
      },
      onScaleUpdate: (details) {
        final prev = _lastFocalPoint;
        _lastFocalPoint = details.focalPoint;

        if (details.scale != 1.0 && (details.scale - 1.0).abs() > 0.015) {
          _sendInput({'type': 'pinch_zoom', 'delta_scale': details.scale});
          return;
        }

        if (prev == null) return;
        final delta = details.focalPoint - prev;

        if (details.pointerCount >= 2 || _lastPointerCount >= 2) {
          final dy = (-delta.dy * 1.5).round();
          final dx = (-delta.dx * 1.5).round();
          if (dx != 0 || dy != 0) {
            _sendInput({'type': 'scroll', 'dx': dx, 'dy': dy});
          }
        } else {
          _sendInput({
            'type': 'mouse_move_delta',
            'dx': delta.dx * _sensitivity,
            'dy': delta.dy * _sensitivity,
          });
        }
      },
      onScaleEnd: (details) {
        if (_lastPointerCount >= 2 && details.pointerCount == 0) {
          HapticFeedback.lightImpact();
          _sendInput({'type': 'mouse_button', 'button': 'right', 'down': true});
          _sendInput({'type': 'mouse_button', 'button': 'right', 'down': false});
        }
        _lastFocalPoint = null;
        _lastPointerCount = 0;
      },
      child: overlayMode
          ? const SizedBox.expand()
          : _glassCard(
              padding: const EdgeInsets.all(16),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'SENSITIVITY ${_sensitivity.toStringAsFixed(1)}x',
                        style: const TextStyle(fontSize: 10, color: Colors.white60, letterSpacing: 0.8),
                      ),
                      SizedBox(
                        width: 140,
                        child: Slider(
                          min: 0.5,
                          max: 3.0,
                          activeColor: _accentSky,
                          thumbColor: _accentSky,
                          value: _sensitivity,
                          onChanged: (v) => setState(() => _sensitivity = v),
                        ),
                      ),
                    ],
                  ),
                  const Column(
                    children: [
                      Icon(Icons.touch_app_outlined, size: 32, color: _accentSky),
                      SizedBox(height: 8),
                      Text(
                        'PRECISION TRACKPAD',
                        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, letterSpacing: 1.2),
                      ),
                      SizedBox(height: 4),
                      Text(
                        '1-Tap Left Click • 2-Tap Right Click • 2-Finger Scroll • Pinch Zoom',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 11, color: Colors.white54),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                ],
              ),
            ),
    );
  }

  Widget _mouseHardwareButton(String label, String button) {
    return Listener(
      onPointerDown: (_) {
        HapticFeedback.lightImpact();
        _sendInput({'type': 'mouse_button', 'button': button, 'down': true});
      },
      onPointerUp: (_) {
        _sendInput({'type': 'mouse_button', 'button': button, 'down': false});
      },
      child: _glassCard(
        padding: EdgeInsets.zero,
        child: Center(
          child: Text(
            label,
            style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, letterSpacing: 0.9),
          ),
        ),
      ),
    );
  }

  Widget _buildModifierKeyBar() {
    const keys = [
      'Ctrl', 'Alt', 'Win', 'Tab', 'Esc',
      'F1', 'F2', 'F3', 'F4', 'F5', 'F6', 'F7', 'F8', 'F9', 'F10', 'F11', 'F12',
    ];
    return SizedBox(
      height: 38,
      child: ListView.separated(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        scrollDirection: Axis.horizontal,
        itemCount: keys.length,
        separatorBuilder: (_, __) => const SizedBox(width: 6),
        itemBuilder: (context, index) {
          final k = keys[index];
          return InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () {
              HapticFeedback.selectionClick();
              _sendInput({'type': 'key', 'key': k.toLowerCase(), 'down': true});
              _sendInput({'type': 'key', 'key': k.toLowerCase(), 'down': false});
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: _glassFill,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: _glassBorder),
              ),
              child: Text(k, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600)),
            ),
          );
        },
      ),
    );
  }

  Widget _buildBottomDock() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
      child: _glassCard(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceAround,
          children: [
            _dockTab(
              icon: Icons.track_changes,
              label: 'Trackpad',
              active: _workspaceMode == WorkspaceMode.trackpadOnly,
              onTap: () => _setWorkspaceMode(WorkspaceMode.trackpadOnly),
            ),
            _dockTab(
              icon: Icons.desktop_windows,
              label: 'Live Screen',
              active: _workspaceMode == WorkspaceMode.liveScreen,
              onTap: () => _setWorkspaceMode(WorkspaceMode.liveScreen),
            ),
            _dockTab(
              icon: Icons.monitor,
              label: _activeDisplay,
              active: false,
              onTap: _toggleDisplay,
            ),
            _dockTab(
              icon: Icons.visibility_off,
              label: _privacyScreenOn ? 'Privacy ON' : 'Privacy',
              active: _privacyScreenOn,
              onTap: _togglePrivacyScreen,
            ),
            _dockTab(
              icon: Icons.content_paste,
              label: 'Clip/Pro',
              active: false,
              onTap: _openProToolsSheet,
            ),
          ],
        ),
      ),
    );
  }

  Widget _dockTab({
    required IconData icon,
    required String label,
    required bool active,
    required VoidCallback onTap,
  }) {
    final color = active ? _accentSky : Colors.white70;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 19, color: color),
            const SizedBox(height: 2),
            Text(label, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: color)),
          ],
        ),
      ),
    );
  }

  void _openDevicesSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF121218),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (context) {
        return Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('Multi-PC Address Book & Pairing', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _deviceIdController,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: '9-Digit Host ID',
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.icon(
                    onPressed: () {
                      Navigator.pop(context);
                      setState(() {});
                    },
                    icon: const Icon(Icons.qr_code_scanner, size: 18),
                    label: const Text('Pair'),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              ..._addressBook.map(
                (d) => ListTile(
                  leading: Icon(
                    Icons.computer,
                    color: d.online ? const Color(0xFF22C55E) : Colors.white38,
                  ),
                  title: Text('${d.name} (${d.id})'),
                  subtitle: Text('${d.address} • ${d.online ? "Online" : "Offline"}'),
                  trailing: d.online
                      ? FilledButton.tonal(
                          onPressed: () {
                            _deviceIdController.text = d.id;
                            Navigator.pop(context);
                            _setWorkspaceMode(WorkspaceMode.liveScreen);
                          },
                          child: const Text('Connect'),
                        )
                      : OutlinedButton(
                          onPressed: () => _sendWakeOnLan(d),
                          child: const Text('Wake (WoL)'),
                        ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  void _openProToolsSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF121218),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (context) {
        return Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('Bidirectional Clipboard & Text Injection',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
              const SizedBox(height: 10),
              TextField(
                controller: _clipboardController,
                decoration: const InputDecoration(
                  hintText: 'Type or paste text to send to Windows...',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  OutlinedButton(
                    onPressed: () {
                      _sendInput({'type': 'text', 'text': _clipboardController.text});
                      Navigator.pop(context);
                    },
                    child: const Text('Type Directly'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: () {
                      _sendInput({'type': 'clipboard_set', 'text': _clipboardController.text});
                      Navigator.pop(context);
                    },
                    child: const Text('Sync Clipboard'),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}
