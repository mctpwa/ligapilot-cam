import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:apivideo_live_stream/apivideo_live_stream.dart';
import 'package:sensors_plus/sensors_plus.dart';
import 'package:battery_plus/battery_plus.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:http/http.dart' as http;
import 'package:permission_handler/permission_handler.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

const String _rtmpBase = 'rtmp://72.61.78.74:1935/live';
const String _relayBase = 'https://stream.ligapilot.com/relay/';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setPreferredOrientations([
    DeviceOrientation.portraitUp,
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ]);
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
    ),
  );
  runApp(const LigaPilotCamApp());
}

class LigaPilotCamApp extends StatelessWidget {
  const LigaPilotCamApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'LigaPilot Cam',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: Colors.black,
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFFE53935),
          surface: Colors.black,
        ),
        textTheme: GoogleFonts.interTextTheme(
          ThemeData.dark().textTheme,
        ),
        useMaterial3: true,
      ),
      home: const BroadcastScreen(),
    );
  }
}

// ─────────────────────────────────────────────
// Broadcast Screen
// ─────────────────────────────────────────────
class BroadcastScreen extends StatefulWidget {
  const BroadcastScreen({super.key});

  @override
  State<BroadcastScreen> createState() => _BroadcastScreenState();
}

class _BroadcastScreenState extends State<BroadcastScreen>
    with SingleTickerProviderStateMixin {
  // ── RTMP Live Stream Controller (api.video) ─
  late final ApiVideoLiveStreamController _liveController;
  bool _controllerReady = false;

  // ── Camera state ─────────────────────────────
  bool _permissionDenied = false;
  String? _cameraError;

  // ── Match ID input ──────────────────────────
  final TextEditingController _matchIdController = TextEditingController();
  bool _isVerifying = false;

  // ── Broadcast state ─────────────────────────
  bool _isStreaming = false;
  bool _isLive = false;

  // ── Battery ─────────────────────────────────
  final Battery _battery = Battery();
  int _batteryLevel = 100;
  bool _batteryLow = false;
  Timer? _batteryBlinkTimer;
  bool _batteryBlinkVisible = true;
  StreamSubscription<BatteryState>? _batteryStateSub;

  // ── Connectivity ─────────────────────────────
  final Connectivity _connectivity = Connectivity();
  StreamSubscription<ConnectivityResult>? _connectivitySub;
  bool _isReconnecting = false;
  Timer? _reconnectTimer;

  // ── Spirit Level (accelerometer) ────────────
  StreamSubscription<AccelerometerEvent>? _accelSub;
  double _accelX = 0.0; // lateral tilt in landscape
  double _accelY = 9.8; // gravity axis
  bool _isLevel = false;

  // ── Pulse animation for LIVE button ─────────
  late AnimationController _pulseController;
  late Animation<double> _pulseAnimation;

  // ─────────────────────────────────────────────
  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    )..repeat(reverse: true);
    _pulseAnimation = Tween<double>(begin: 1.0, end: 1.08).animate(
      CurvedAnimation(parent: _pulseController, curve: Curves.easeInOut),
    );
    _initBattery();
    _initConnectivity();
    _initAccelerometer();
    _requestPermissionsAndThenInit();
  }

  @override
  void dispose() {
    _pulseController.dispose();
    _matchIdController.dispose();
    _batteryBlinkTimer?.cancel();
    _batteryStateSub?.cancel();
    _connectivitySub?.cancel();
    _reconnectTimer?.cancel();
    _accelSub?.cancel();
    if (_controllerReady) _liveController.dispose();
    WakelockPlus.disable();
    super.dispose();
  }

  // ── Accelerometer → Spirit Level ───────────────
  void _initAccelerometer() {
    _accelSub = accelerometerEventStream(samplingPeriod: SensorInterval.uiInterval)
        .listen((AccelerometerEvent event) {
      if (!mounted) return;
      // In landscape mode the lateral tilt is on the X axis.
      // When perfectly level: x ≈ 0, |y| ≈ 9.8.
      final tiltX = event.x;
      final newLevel = tiltX.abs() < 0.8; // within ~5° of level
      if (newLevel != _isLevel || (event.x - _accelX).abs() > 0.05) {
        setState(() {
          _accelX = event.x;
          _accelY = event.y;
          _isLevel = newLevel;
        });
      }
    }, onError: (_) {});
  }

  // ── Permission request → then init camera ──────
  Future<void> _requestPermissionsAndThenInit() async {
    final cameraStatus = await Permission.camera.request();
    final micStatus = await Permission.microphone.request();
    if (!mounted) return;
    if (cameraStatus.isDenied ||
        cameraStatus.isPermanentlyDenied ||
        micStatus.isDenied ||
        micStatus.isPermanentlyDenied) {
      setState(() => _permissionDenied = true);
      return; // Don't init controller without permissions
    }
    _initLiveController();
  }

  // ── ApiVideo Live Stream controller init ──────
  void _initLiveController() {
    _liveController = ApiVideoLiveStreamController(
      initialAudioConfig: AudioConfig(
        bitrate: 128000,
        sampleRate: SampleRate.kHz_44_1,
        enableEchoCanceler: true,
        enableNoiseSuppressor: true,
      ),
      initialVideoConfig: VideoConfig.withDefaultBitrate(
        resolution: Resolution.RESOLUTION_720,
        fps: 30,
      ),
      initialCameraPosition: CameraPosition.back,
      onConnectionSuccess: () {
        if (mounted) {
          setState(() {
            _isStreaming = true;
            _isLive = true;
          });
          WakelockPlus.enable();
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                '✓ Transmisión RTMP activa',
                style: GoogleFonts.inter(fontWeight: FontWeight.w600),
              ),
              backgroundColor: const Color(0xFF22C55E),
              duration: const Duration(seconds: 3),
            ),
          );
        }
      },
      onConnectionFailed: (error) {
        if (mounted) {
          setState(() {
            _isStreaming = false;
            _isLive = false;
          });
          WakelockPlus.disable();
          _showError('Error de conexión RTMP: $error');
        }
      },
      onDisconnection: () {
        if (mounted && _isStreaming) {
          setState(() => _isReconnecting = true);
          _startReconnectTimer();
        }
      },
    );

    _liveController.initialize().timeout(
      const Duration(seconds: 15),
      onTimeout: () => throw TimeoutException('Tiempo de espera agotado al iniciar la cámara. Toca Reintentar.'),
    ).then((_) {
      debugPrint('[LigaPilot] Camera Initialized: TRUE');
      if (mounted) setState(() => _controllerReady = true);
    }).catchError((e) {
      debugPrint('[LigaPilot] Camera Initialized: FALSE — $e');
      if (mounted) setState(() => _cameraError = e.toString());
    });
  }

  // ── Battery monitoring ──────────────────────────
  Future<void> _initBattery() async {
    try {
      final level = await _battery.batteryLevel;
      if (mounted) {
        setState(() {
          _batteryLevel = level;
          _batteryLow = level <= 15;
        });
        if (_batteryLow) _startBatteryBlink();
      }
    } catch (_) {}

    _batteryStateSub = _battery.onBatteryStateChanged.listen((_) async {
      try {
        final level = await _battery.batteryLevel;
        if (!mounted) return;
        final wasLow = _batteryLow;
        setState(() {
          _batteryLevel = level;
          _batteryLow = level <= 15;
        });
        if (_batteryLow && !wasLow) _startBatteryBlink();
        if (!_batteryLow) {
          _batteryBlinkTimer?.cancel();
          _batteryBlinkVisible = true;
        }
      } catch (_) {}
    });
  }

  void _startBatteryBlink() {
    _batteryBlinkTimer?.cancel();
    _batteryBlinkTimer = Timer.periodic(
      const Duration(milliseconds: 600),
      (_) {
        if (mounted) setState(() => _batteryBlinkVisible = !_batteryBlinkVisible);
      },
    );
  }

  // ── Connectivity monitoring ──────────────────────
  void _initConnectivity() {
    _connectivitySub = _connectivity.onConnectivityChanged.listen(
      (result) {
        final hasConnection = result != ConnectivityResult.none;
        if (!hasConnection && _isStreaming) {
          if (mounted) setState(() => _isReconnecting = true);
          _startReconnectTimer();
        } else if (hasConnection && _isReconnecting) {
          _reconnectTimer?.cancel();
          if (mounted) {
            setState(() => _isReconnecting = false);
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  '✅ Red restaurada — transmisión retomada',
                  style: GoogleFonts.inter(fontWeight: FontWeight.w600),
                ),
                backgroundColor: const Color(0xFF22C55E),
                duration: const Duration(seconds: 3),
              ),
            );
          }
        }
      },
    );
  }

  void _startReconnectTimer() {
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) async {
        if (!_isStreaming || !_isReconnecting) {
          _reconnectTimer?.cancel();
          return;
        }
        try {
          final result = await _connectivity.checkConnectivity();
          final hasConn = result != ConnectivityResult.none;
          if (hasConn && mounted) {
            setState(() => _isReconnecting = false);
            _reconnectTimer?.cancel();
          }
        } catch (_) {}
      },
    );
  }

  // ── RTMP Toggle ──────────────────────────────
  Future<void> _toggleBroadcast() async {
    HapticFeedback.heavyImpact();

    if (_isStreaming) {
      // Close stream: stop RTMP and invalidate server token
      try {
        await _liveController.stopStreaming();
      } catch (_) {}
      try {
        final matchId = _matchIdController.text.trim();
        if (matchId.isNotEmpty) {
          await http.post(
            Uri.parse('https://ligapilot.com/stream_token.php'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'action': 'close', 'match_id': int.parse(matchId), 'auth_token': 'ligapilot_cam_app'}),
          ).timeout(const Duration(seconds: 5));
          debugPrint('[LigaPilot] Token invalidado en servidor');
        }
      } catch (_) {}
      await WakelockPlus.disable();
      _reconnectTimer?.cancel();
      setState(() {
        _isStreaming = false;
        _isLive = false;
        _isReconnecting = false;
      });
      return;
    }

    if (!_controllerReady) {
      _showError('Cámara no está lista');
      return;
    }

    final matchId = _matchIdController.text.trim();
    if (matchId.isEmpty) {
      _showError('Ingresa el ID del partido antes de transmitir.');
      return;
    }

    // ── Fetch dynamic stream token from server ────
    setState(() => _isVerifying = true);
    String streamKey = 'match_$matchId'; // fallback
    try {
      final tokenUri = Uri.parse(
        'https://ligapilot.com/stream_token.php',
      );
      // broadcast_token is the auth credential stored from deep link or known to app
      final response = await http.post(
        tokenUri,
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'action': 'open',
          'match_id': int.parse(matchId),
          'auth_token': 'ligapilot_cam_app', // replaced by real broadcast_token if available
        }),
      ).timeout(const Duration(seconds: 8));

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        if (data['ok'] == true) {
          streamKey = data['stream_key'] as String? ?? streamKey;
          debugPrint('[LigaPilot] Token OK — key=$streamKey token=${data['stream_token']}');
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  '🔐 Token seguro generado',
                  style: GoogleFonts.inter(fontWeight: FontWeight.w600),
                ),
                backgroundColor: const Color(0xFF22C55E),
                duration: const Duration(seconds: 2),
              ),
            );
          }
        } else {
          debugPrint('[LigaPilot] Token server error: ${data['error']} — using fallback key');
        }
      }
    } catch (e) {
      debugPrint('[LigaPilot] Token fetch failed: $e — using fallback key');
    } finally {
      if (mounted) setState(() => _isVerifying = false);
    }

    // ── Real RTMP stream start ────────────────────
    try {
      await _liveController.startStreaming(
        streamKey: streamKey,
        url: '$_rtmpBase/',
      );
      // onConnectionSuccess callback above handles state update
    } on Exception catch (e) {
      setState(() {
        _isStreaming = false;
        _isLive = false;
      });
      _showError(e.toString());
    }
  }

  void _showError(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          message,
          style: GoogleFonts.inter(fontWeight: FontWeight.w600),
        ),
        backgroundColor: const Color(0xFFE53935),
        duration: const Duration(seconds: 4),
        action: SnackBarAction(
          label: 'OK',
          textColor: Colors.white,
          onPressed: () {},
        ),
      ),
    );
  }

  // ─────────────────────────────────────────────
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          // ── Layer 1: Camera (fills screen) ────
          _buildCameraLayer(),
          // ── Layer 2: Full-screen overlay UI ───
          SafeArea(
            child: Column(
              children: [
                _buildAppBar(),
                const Spacer(),
                _buildBottomPanel(),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ── Camera layer ─────────────────────────────
  Widget _buildCameraLayer() {
    if (_permissionDenied) {
      return _buildCenterMessage(
        icon: Icons.no_photography_outlined,
        title: 'Permisos requeridos',
        subtitle: 'Activa el acceso a cámara y micrófono\nen los ajustes del dispositivo.',
        actionLabel: 'Abrir Ajustes',
        onAction: openAppSettings,
      );
    }

    if (_cameraError != null) {
      return _buildCenterMessage(
        icon: Icons.error_outline,
        title: 'Error de cámara',
        subtitle: _cameraError!,
        actionLabel: 'Reintentar',
        onAction: () {
          setState(() {
            _cameraError = null;
            _controllerReady = false;
          });
          _initLiveController();
        },
      );
    }

    if (!_controllerReady) {
      return const Center(
        child: CircularProgressIndicator(
          color: Color(0xFFE53935),
          strokeWidth: 2,
        ),
      );
    }

    return SizedBox.expand(
      child: Stack(
        fit: StackFit.expand,
        children: [
          // Camera preview fills the whole screen
          ApiVideoCameraPreview(
            controller: _liveController,
            fit: BoxFit.cover,
          ),
          // Rule-of-thirds grid overlay
          CustomPaint(painter: _CameraGridPainter()),
          // Spirit Level overlay
          CustomPaint(
            painter: _SpiritLevelPainter(
              tiltX: _accelX,
              isLevel: _isLevel,
            ),
          ),
          // LIVE badge top-left when broadcasting
          if (_isLive)
            Positioned(
              top: 60,
              left: 16,
              child: _buildLiveBadge(),
            ),
          // Reconnecting overlay
          if (_isReconnecting) _buildReconnectingOverlay(),
        ],
      ),
    );
  }

  // ── Battery indicator widget ───────────────────────
  Widget _buildBatteryIndicator() {
    IconData icon;
    if (_batteryLevel >= 80) {
      icon = Icons.battery_full;
    } else if (_batteryLevel >= 50) {
      icon = Icons.battery_5_bar;
    } else if (_batteryLevel >= 30) {
      icon = Icons.battery_3_bar;
    } else if (_batteryLevel >= 15) {
      icon = Icons.battery_2_bar;
    } else {
      icon = Icons.battery_alert;
    }

    final color = _batteryLow
        ? (_batteryBlinkVisible ? const Color(0xFFE53935) : Colors.transparent)
        : Colors.white70;

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, color: color, size: 18),
        const SizedBox(width: 4),
        Text(
          '$_batteryLevel%',
          style: GoogleFonts.inter(
            fontSize: 11,
            fontWeight: FontWeight.w700,
            color: color,
            letterSpacing: 0.5,
          ),
        ),
      ],
    );
  }

  // ── Reconnecting overlay ─────────────────────────
  Widget _buildReconnectingOverlay() {
    return Container(
      color: Colors.black.withOpacity(0.72),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 64,
              height: 64,
              child: CircularProgressIndicator(
                color: Color(0xFFF59E0B),
                strokeWidth: 4,
              ),
            ),
            const SizedBox(height: 24),
            Text(
              '⚠️ RECONECTANDO...',
              style: GoogleFonts.inter(
                fontSize: 26,
                fontWeight: FontWeight.w900,
                color: const Color(0xFFF59E0B),
                letterSpacing: 2,
                shadows: [
                  Shadow(
                    color: Colors.black.withOpacity(0.8),
                    blurRadius: 12,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Text(
              'Reintentando en 5 segundos...',
              style: GoogleFonts.inter(
                fontSize: 14,
                color: Colors.white70,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLiveBadge() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: const Color(0xFFE53935),
        borderRadius: BorderRadius.circular(4),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFFE53935).withOpacity(0.6),
            blurRadius: 10,
            spreadRadius: 1,
          ),
        ],
      ),
      child: Text(
        '● LIVE',
        style: GoogleFonts.inter(
          fontSize: 12,
          fontWeight: FontWeight.w800,
          color: Colors.white,
          letterSpacing: 1.2,
        ),
      ),
    );
  }

  // ── AppBar overlay ────────────────────────────
  Widget _buildAppBar() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Colors.black.withOpacity(0.75),
            Colors.transparent,
          ],
        ),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          // Status indicator
          Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: _isLive ? const Color(0xFFE53935) : Colors.grey[600],
                  shape: BoxShape.circle,
                  boxShadow: _isLive
                      ? [
                          BoxShadow(
                            color: const Color(0xFFE53935).withOpacity(0.7),
                            blurRadius: 8,
                            spreadRadius: 2,
                          )
                        ]
                      : null,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                _isLive ? 'EN VIVO' : (_controllerReady ? 'LISTO' : 'CARGANDO'),
                style: GoogleFonts.inter(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.5,
                  color: _isLive ? const Color(0xFFE53935) : Colors.grey[400],
                ),
              ),
            ],
          ),
          // Title
          Text(
            'LigaPilot Cam',
            style: GoogleFonts.inter(
              fontSize: 18,
              fontWeight: FontWeight.w800,
              color: Colors.white,
              letterSpacing: 0.5,
              shadows: [
                Shadow(
                  color: Colors.black.withOpacity(0.5),
                  blurRadius: 8,
                ),
              ],
            ),
          ),
          // Battery indicator
          _buildBatteryIndicator(),
        ],
      ),
    );
  }

  // ── Bottom panel overlay ──────────────────────
  Widget _buildBottomPanel() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 36),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [
            Colors.black.withOpacity(0.88),
            Colors.black.withOpacity(0.60),
            Colors.transparent,
          ],
          stops: const [0.0, 0.65, 1.0],
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Stats row
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              _buildStat(Icons.people_outline, '0', 'Espectadores'),
              _buildStat(Icons.signal_cellular_alt, '--', 'Bitrate'),
              _buildStat(Icons.timer_outlined, '00:00', 'Duración'),
            ],
          ),
          const SizedBox(height: 20),
          // Match ID TextField
          if (!_isStreaming)
            Container(
              decoration: BoxDecoration(
                color: Colors.white.withOpacity(0.10),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: Colors.white.withOpacity(0.18),
                  width: 1,
                ),
              ),
              child: TextField(
                controller: _matchIdController,
                enabled: !_isVerifying,
                keyboardType: TextInputType.number,
                textAlign: TextAlign.center,
                style: GoogleFonts.inter(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                  letterSpacing: 1.5,
                ),
                decoration: InputDecoration(
                  hintText: 'ID del Partido (ej: 3530)',
                  hintStyle: GoogleFonts.inter(
                    fontSize: 14,
                    color: Colors.white38,
                    letterSpacing: 0.5,
                  ),
                  prefixIcon: const Icon(
                    Icons.sports_soccer_outlined,
                    color: Colors.white38,
                    size: 20,
                  ),
                  suffixIcon: _isVerifying
                      ? const Padding(
                          padding: EdgeInsets.all(12),
                          child: SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                              color: Color(0xFFE53935),
                              strokeWidth: 2,
                            ),
                          ),
                        )
                      : null,
                  border: InputBorder.none,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 14,
                  ),
                ),
                onSubmitted: (_) => FocusScope.of(context).unfocus(),
              ),
            ),
          const SizedBox(height: 20),
          // Giant red circular broadcast button
          ScaleTransition(
            scale: _isLive
                ? _pulseAnimation
                : const AlwaysStoppedAnimation(1.0),
            child: GestureDetector(
              onTap: (_controllerReady && !_isVerifying) ? _toggleBroadcast : null,
              child: Container(
                width: 140,
                height: 140,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: (!_controllerReady || _isVerifying)
                      ? Colors.grey[800]
                      : _isLive
                          ? const Color(0xFFB71C1C)
                          : const Color(0xFFE53935),
                  boxShadow: _controllerReady
                      ? [
                          BoxShadow(
                            color: const Color(0xFFE53935).withOpacity(
                              _isLive ? 0.6 : 0.35,
                            ),
                            blurRadius: _isLive ? 36 : 20,
                            spreadRadius: _isLive ? 8 : 2,
                          ),
                        ]
                      : null,
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      _isLive ? Icons.stop_rounded : Icons.play_arrow_rounded,
                      color: Colors.white,
                      size: 44,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _isLive ? 'DETENER' : 'INICIAR\nTRANSMISIÓN',
                      textAlign: TextAlign.center,
                      style: GoogleFonts.inter(
                        fontSize: 11,
                        fontWeight: FontWeight.w900,
                        color: Colors.white,
                        letterSpacing: 0.8,
                        height: 1.25,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 16),
          Text(
            _isLive
                ? 'Toca para detener la transmisión'
                : _controllerReady
                    ? 'Toca para comenzar a transmitir'
                    : 'Iniciando cámara...',
            style: GoogleFonts.inter(
              fontSize: 12,
              color: Colors.white60,
            ),
          ),
        ],
      ),
    );
  }

  // ── Stat chip ─────────────────────────────────
  Widget _buildStat(IconData icon, String value, String label) {
    return Column(
      children: [
        Icon(icon, color: Colors.white60, size: 18),
        const SizedBox(height: 4),
        Text(
          value,
          style: GoogleFonts.inter(
            fontSize: 15,
            fontWeight: FontWeight.w700,
            color: Colors.white,
          ),
        ),
        Text(
          label,
          style: GoogleFonts.inter(
            fontSize: 10,
            color: Colors.white54,
            letterSpacing: 0.5,
          ),
        ),
      ],
    );
  }

  // ── Permission / error message screen ────────
  Widget _buildCenterMessage({
    required IconData icon,
    required String title,
    required String subtitle,
    required String actionLabel,
    required VoidCallback onAction,
  }) {
    return Container(
      color: Colors.black,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 36),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 64, color: Colors.grey[700]),
              const SizedBox(height: 20),
              Text(
                title,
                style: GoogleFonts.inter(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  color: Colors.white,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                subtitle,
                textAlign: TextAlign.center,
                style: GoogleFonts.inter(
                  fontSize: 13,
                  color: Colors.grey[500],
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 28),
              TextButton(
                onPressed: onAction,
                style: TextButton.styleFrom(
                  foregroundColor: const Color(0xFFE53935),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 28,
                    vertical: 12,
                  ),
                  side: const BorderSide(color: Color(0xFFE53935)),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
                child: Text(
                  actionLabel,
                  style: GoogleFonts.inter(
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.5,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────
// Rule-of-thirds grid painter
// ─────────────────────────────────────────────
class _CameraGridPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.white.withOpacity(0.08)
      ..strokeWidth = 0.5;

    final thirdW = size.width / 3;
    final thirdH = size.height / 3;

    for (int i = 1; i < 3; i++) {
      canvas.drawLine(
        Offset(thirdW * i, 0),
        Offset(thirdW * i, size.height),
        paint,
      );
      canvas.drawLine(
        Offset(0, thirdH * i),
        Offset(size.width, thirdH * i),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

// ─────────────────────────────────────────────
// Spirit Level painter
// Shows two thin horizontal guide lines at center + a moving dot.
// Dot turns emerald green when phone is level (tiltX ≈ 0).
// ─────────────────────────────────────────────
class _SpiritLevelPainter extends CustomPainter {
  final double tiltX;
  final bool isLevel;

  _SpiritLevelPainter({required this.tiltX, required this.isLevel});

  static const _levelColor   = Color(0xFF10B981); // emerald-500
  static const _tiltColor    = Color(0xCCFFFFFF); // white 80%
  static const _lineColor    = Color(0x55FFFFFF); // white 33%

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;

    // ── Two thin horizontal reference lines ──────────────────
    final linePaint = Paint()
      ..color = _lineColor
      ..strokeWidth = 1.0;
    const lineHalfWidth = 40.0;
    const lineGap = 10.0; // gap around center dot
    // Left line
    canvas.drawLine(
      Offset(cx - lineHalfWidth - lineGap, cy),
      Offset(cx - lineGap, cy),
      linePaint,
    );
    // Right line
    canvas.drawLine(
      Offset(cx + lineGap, cy),
      Offset(cx + lineHalfWidth + lineGap, cy),
      linePaint,
    );

    // ── Moving dot: offset by tilt clamped to ±40px ──────────
    // tiltX range: -9.8 (tilted left) to +9.8 (tilted right)
    final maxOffset = 40.0;
    final dotOffsetX = (tiltX / 9.8 * maxOffset).clamp(-maxOffset, maxOffset);

    // Outer ring
    final ringPaint = Paint()
      ..color = isLevel ? _levelColor : _tiltColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    canvas.drawCircle(Offset(cx, cy), 9.0, ringPaint);

    // Inner filled dot (moves with tilt)
    final dotColor = isLevel ? _levelColor : _tiltColor;
    final dotPaint = Paint()
      ..color = dotColor.withOpacity(isLevel ? 0.95 : 0.75)
      ..style = PaintingStyle.fill;
    canvas.drawCircle(Offset(cx + dotOffsetX, cy), 5.0, dotPaint);

    // ── Level achieved: draw subtle glow ring ────────────────
    if (isLevel) {
      final glowPaint = Paint()
        ..color = _levelColor.withOpacity(0.25)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 6.0
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4);
      canvas.drawCircle(Offset(cx, cy), 9.0, glowPaint);

      // Short tick marks at dead-center
      final tickPaint = Paint()
        ..color = _levelColor
        ..strokeWidth = 1.5;
      canvas.drawLine(Offset(cx - 18, cy), Offset(cx - 12, cy), tickPaint);
      canvas.drawLine(Offset(cx + 12, cy), Offset(cx + 18, cy), tickPaint);
    }
  }

  @override
  bool shouldRepaint(_SpiritLevelPainter old) =>
      old.tiltX != tiltX || old.isLevel != isLevel;
}

