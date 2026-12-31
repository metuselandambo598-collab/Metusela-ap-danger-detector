import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:geolocator/geolocator.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sensors_plus/sensors_plus.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

const String _bgChannelId = 'metusela_copilot_bg';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await _initBackgroundService();
  runApp(const MetuselaApp());
}

Future<void> _initBackgroundService() async {
  final notifications = FlutterLocalNotificationsPlugin();
  const androidChannel = AndroidNotificationChannel(
    _bgChannelId,
    'Metusela Co-Pilot Background',
    description: 'Ufuatiliaji wa safari na mshtuko chinichini',
    importance: Importance.low,
  );
  await notifications
      .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>()
      ?.createNotificationChannel(androidChannel);

  final service = FlutterBackgroundService();
  await service.configure(
    androidConfiguration: AndroidConfiguration(
      onStart: onBackgroundStart,
      autoStart: false,
      isForegroundMode: true,
      notificationChannelId: _bgChannelId,
      initialNotificationTitle: 'Metusela App',
      initialNotificationContent: 'Inafuatilia safari chinichini...',
      foregroundServiceNotificationId: 888,
    ),
    iosConfiguration: IosConfiguration(autoStart: false),
  );
}

@pragma('vm:entry-point')
void onBackgroundStart(ServiceInstance service) async {
  DartPluginRegistrant.ensureInitialized();
  service.on('stopService').listen((_) {
    service.stopSelf();
  });

  Timer.periodic(const Duration(seconds: 5), (timer) async {
    if (service is AndroidServiceInstance) {
      if (!await service.isForegroundService()) return;
      service.setForegroundNotificationInfo(
        title: 'Metusela App (Active)',
        content: 'Safari inaendelea kurekodiwa...',
      );
    }
  });
}

class MetuselaApp extends StatelessWidget {
  const MetuselaApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Metusela App',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.teal),
        useMaterial3: true,
      ),
      home: const CoPilotHomePage(),
    );
  }
}

enum VehicleProfile {
  motorcycle('Pikipiki', 15.0, 23.0),
  car('Gari Dogo', 18.0, 26.0),
  bus('Basi', 21.0, 30.0);

  final String label;
  final double shockThreshold;
  final double severeThreshold;

  const VehicleProfile(this.label, this.shockThreshold, this.severeThreshold);
}

class LogEntry {
  final String category;
  final String vehicle;
  final String timestamp;
  final double magnitude;
  final double distanceKm;
  final double speedKmh;
  final double? latitude;
  final double? longitude;
  final String sha256Hash;

  const LogEntry({
    required this.category,
    required this.vehicle,
    required this.timestamp,
    required this.magnitude,
    required this.distanceKm,
    required this.speedKmh,
    required this.latitude,
    required this.longitude,
    required this.sha256Hash,
  });

  Map<String, dynamic> toJson() => {
        'category': category,
        'vehicle': vehicle,
        'timestamp': timestamp,
        'magnitude': magnitude,
        'distanceKm': distanceKm,
        'speedKmh': speedKmh,
        'latitude': latitude,
        'longitude': longitude,
        'sha256Hash': sha256Hash,
      };

  factory LogEntry.fromJson(Map<String, dynamic> json) {
    double safeNum(dynamic v) {
      final n = (v as num?)?.toDouble() ?? 0.0;
      return n.isFinite ? n : 0.0;
    }

    return LogEntry(
      category: (json['category'] as String?) ?? 'normal_24h',
      vehicle: (json['vehicle'] as String?) ?? 'Gari Dogo',
      timestamp: (json['timestamp'] as String?) ?? '',
      magnitude: safeNum(json['magnitude']),
      distanceKm: safeNum(json['distanceKm']),
      speedKmh: safeNum(json['speedKmh']),
      latitude: (json['latitude'] as num?)?.toDouble(),
      longitude: (json['longitude'] as num?)?.toDouble(),
      sha256Hash: (json['sha256Hash'] as String?) ?? '',
    );
  }
}

class CoPilotHomePage extends StatefulWidget {
  const CoPilotHomePage({super.key});

  @override
  State<CoPilotHomePage> createState() => _CoPilotHomePageState();
}

class _CoPilotHomePageState extends State<CoPilotHomePage> {
  static const double _noiseDeadzone = 0.35;
  static const Duration _shockCooldown = Duration(seconds: 3);

  StreamSubscription<UserAccelerometerEvent>? _accelSub;
  StreamSubscription<Position>? _posSub;
  Timer? _alarmTimer;
  Future<void> _persistQueue = Future.value();

  VehicleProfile _vehicle = VehicleProfile.car;
  String _deletePin = '1234';
  String _emergencyPhone = '';
  double? _lastLat;
  double? _lastLng;
  Position? _lastPos;

  bool _active = false;
  bool _stopping = false;
  bool _alarmActive = false;
  DateTime? _lastShockLoggedAt;

  double _latestMag = 0.0;
  double _distanceKm = 0.0;
  double _speedKmh = 0.0;
  String _shockStatus = 'Hakuna Kuamuliwa';

  final List<LogEntry> _normalLogs24h = [];
  final List<LogEntry> _lockedEvents = [];

  @override
  void initState() {
    super.initState();
    _loadPersistedData();
  }

  @override
  void dispose() {
    _alarmTimer?.cancel();
    unawaited(_accelSub?.cancel());
    unawaited(_posSub?.cancel());
    super.dispose();
  }

  Future<File> _storeFile() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}/metusela_copilot_v4.json');
  }

  Future<void> _loadPersistedData() async {
    try {
      final file = await _storeFile();
      if (!await file.exists()) return;
      final raw = await file.readAsString();
      if (raw.trim().isEmpty) return;

      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;

      final settings = decoded['settings'];
      String pin = _deletePin;
      String phone = _emergencyPhone;
      double? lat = _lastLat;
      double? lng = _lastLng;
      VehicleProfile profile = _vehicle;

      if (settings is Map<String, dynamic>) {
        pin = (settings['pin'] as String?) ?? pin;
        phone = (settings['emergency_phone'] as String?) ?? phone;
        lat = (settings['last_lat'] as num?)?.toDouble();
        lng = (settings['last_lng'] as num?)?.toDouble();
        profile = VehicleProfile.values.firstWhere(
          (v) => v.name == settings['vehicle'],
          orElse: () => VehicleProfile.car,
        );
      }

      final cutoff = DateTime.now().subtract(const Duration(hours: 24));
      final loadedNormal = <LogEntry>[];
      if (decoded['normal_24h'] is List) {
        for (final item in decoded['normal_24h'] as List) {
          if (item is Map<String, dynamic>) {
            final entry = LogEntry.fromJson(item);
            final dt = DateTime.tryParse(entry.timestamp);
            if (dt == null || dt.isAfter(cutoff)) loadedNormal.add(entry);
          }
        }
      }

      final loadedLocked = <LogEntry>[];
      if (decoded['locked_events'] is List) {
        for (final item in decoded['locked_events'] as List) {
          if (item is Map<String, dynamic>) {
            loadedLocked.add(LogEntry.fromJson(item));
          }
        }
      }

      if (!mounted) return;
      setState(() {
        _deletePin = pin;
        _emergencyPhone = phone;
        _lastLat = lat;
        _lastLng = lng;
        _vehicle = profile;
        _normalLogs24h
          ..clear()
          ..addAll(loadedNormal);
        _lockedEvents
          ..clear()
          ..addAll(loadedLocked);
      });
    } catch (_) {}
  }

  void _enqueuePersist() {
    final normalSnap = _normalLogs24h.map((e) => e.toJson()).toList();
    final lockedSnap = _lockedEvents.map((e) => e.toJson()).toList();
    final settings = {
      'pin': _deletePin,
      'emergency_phone': _emergencyPhone,
      'last_lat': _lastLat,
      'last_lng': _lastLng,
      'vehicle': _vehicle.name,
    };

    _persistQueue = _persistQueue.then((_) async {
      try {
        final file = await _storeFile();
        await file.writeAsString(
          jsonEncode({
            'settings': settings,
            'normal_24h': normalSnap,
            'locked_events': lockedSnap,
          }),
          flush: true,
        );
      } catch (_) {}
    });
  }

  String _computeHash({
    required String category,
    required String vehicle,
    required String ts,
    required double mag,
    required double dist,
    required double speed,
    required double? lat,
    required double? lng,
  }) {
    final raw =
        '$category|$vehicle|$ts|${mag.toStringAsFixed(4)}|${dist.toStringAsFixed(4)}|${speed.toStringAsFixed(2)}|${lat ?? ''}|${lng ?? ''}';
    return sha256.convert(utf8.encode(raw)).toString();
  }

  bool _verifyEntry(LogEntry item) {
    final expected = _computeHash(
      category: item.category,
      vehicle: item.vehicle,
      ts: item.timestamp,
      mag: item.magnitude,
      dist: item.distanceKm,
      speed: item.speedKmh,
      lat: item.latitude,
      lng: item.longitude,
    );
    return expected == item.sha256Hash;
  }

  Future<bool> _ensureLocationPermission() async {
    final enabled = await Geolocator.isLocationServiceEnabled();
    if (!enabled) return false;
    var perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied) {
      perm = await Geolocator.requestPermission();
    }
    return perm == LocationPermission.always ||
        perm == LocationPermission.whileInUse;
  }

  void _triggerEmergencyAlarm() {
    if (_alarmActive) return;
    setState(() => _alarmActive = true);
    _alarmTimer?.cancel();
    _alarmTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      HapticFeedback.heavyImpact();
      SystemSound.play(SystemSoundType.alert);
    });
  }

  void _stopEmergencyAlarm() {
    _alarmTimer?.cancel();
    _alarmTimer = null;
    if (mounted && _alarmActive) {
      setState(() => _alarmActive = false);
    }
  }

  Future<void> _sendSmsIntent() async {
    final loc = (_lastLat != null && _lastLng != null)
        ? 'https://maps.google.com/?q=$_lastLat,$_lastLng'
        : 'Eneo halijapatikana';
    final body = Uri.encodeComponent(
      'DHARURA - Metusela App: Mshtuko mkali (${_latestMag.toStringAsFixed(2)} m/s²), Spidi ${_speedKmh.toStringAsFixed(1)} km/h, Chombo: ${_vehicle.label}. Eneo: $loc',
    );
    final uri = Uri.parse('sms:$_emergencyPhone?body=$body');
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri);
    }
  }

  Future<void> _callEmergencyPhone() async {
    if (_emergencyPhone.trim().isEmpty) return;
    final uri = Uri.parse('tel:${_emergencyPhone.trim()}');
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri);
    }
  }

  Future<void> _openMaps() async {
    if (_lastLat == null || _lastLng == null) return;
    final uri = Uri.parse('https://maps.google.com/?q=$_lastLat,$_lastLng');
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  Future<void> _exportFiles(String format) async {
    final dir = await getApplicationDocumentsDirectory();
    final all = [..._lockedEvents, ..._normalLogs24h];

    File outFile;
    if (format == 'csv') {
      final buf = StringBuffer(
        'category,vehicle,timestamp,magnitude,distance_km,speed_kmh,lat,lng,sha256\n',
      );
      for (final e in all) {
        buf.writeln(
          '${e.category},${e.vehicle},${e.timestamp},${e.magnitude.toStringAsFixed(2)},${e.distanceKm.toStringAsFixed(3)},${e.speedKmh.toStringAsFixed(1)},${e.latitude ?? ''},${e.longitude ?? ''},${e.sha256Hash}',
        );
      }
      outFile = File('${dir.path}/metusela_report.csv');
      await outFile.writeAsString(buf.toString(), flush: true);
    } else {
      outFile = File('${dir.path}/metusela_report.json');
      await outFile.writeAsString(
        const JsonEncoder.withIndent('  ').convert({
          'vehicle': _vehicle.label,
          'emergency_phone': _emergencyPhone,
          'records': all.map((e) => e.toJson()).toList(),
        }),
        flush: true,
      );
    }

    await Share.shareXFiles(
      [XFile(outFile.path)],
      text: 'Ripoti ya Metusela App (${format.toUpperCase()})',
    );
  }

  Future<void> _openSettingsDialog() async {
    final phoneCtrl = TextEditingController(text: _emergencyPhone);
    final pinCtrl = TextEditingController(text: _deletePin);
    var selectedVehicle = _vehicle;

    final saved = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setLocal) => AlertDialog(
          title: const Text('Mipangilio & Calibration'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<VehicleProfile>(
                value: selectedVehicle,
                decoration: const InputDecoration(labelText: 'Aina ya Chombo'),
                items: VehicleProfile.values
                    .map(
                      (v) => DropdownMenuItem(
                        value: v,
                        child: Text(
                          '${v.label} (${v.shockThreshold}/${v.severeThreshold} m/s²)',
                        ),
                      ),
                    )
                    .toList(),
                onChanged: (v) {
                  if (v != null) setLocal(() => selectedVehicle = v);
                },
              ),
              TextField(
                controller: phoneCtrl,
                keyboardType: TextInputType.phone,
                decoration: const InputDecoration(labelText: 'Namba ya Dharura'),
              ),
              TextField(
                controller: pinCtrl,
                keyboardType: TextInputType.number,
                obscureText: true,
                decoration: const InputDecoration(labelText: 'PIN (tarakimu 4+)'),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Ghairi'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Hifadhi'),
            ),
          ],
        ),
      ),
    );

    if (saved != true || !mounted) return;
    final cleanPin = pinCtrl.text.trim();
    setState(() {
      _vehicle = selectedVehicle;
      _emergencyPhone = phoneCtrl.text.trim();
      if (cleanPin.length >= 4) _deletePin = cleanPin;
    });
    _enqueuePersist();
    await _persistQueue;
  }

  Future<bool> _verifyPinDialog() async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('PIN ya Kufuta'),
        content: TextField(
          controller: ctrl,
          keyboardType: TextInputType.number,
          obscureText: true,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Ghairi'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(context, ctrl.text.trim() == _deletePin),
            child: const Text('Thibitisha'),
          ),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _confirmAndDeleteLogs(BuildContext tabContext) async {
    final isLockedTab = DefaultTabController.of(tabContext).index == 1;
    final choice = await showDialog<String>(
      context: tabContext,
      builder: (context) => AlertDialog(
        title: const Text('Futa Rekodi'),
        content: Text(
          isLockedTab
              ? 'Kufuta Matukio Yaliyofungwa kunahitaji PIN.'
              : 'Futa rekodi za saa 24 au zote.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Ghairi'),
          ),
          TextButton(
            onPressed: () =>
                Navigator.pop(context, isLockedTab ? 'locked' : 'normal'),
            child: Text(isLockedTab ? 'Futa Yaliyofungwa' : 'Futa Saa 24'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, 'all'),
            child: const Text('Futa Zote'),
          ),
        ],
      ),
    );
    if (choice == null || !mounted) return;

    if (choice == 'locked' || choice == 'all') {
      if (!await _verifyPinDialog()) return;
    }

    setState(() {
      if (choice == 'normal') _normalLogs24h.clear();
      if (choice == 'locked') _lockedEvents.clear();
      if (choice == 'all') {
        _normalLogs24h.clear();
        _lockedEvents.clear();
        _distanceKm = 0.0;
        _latestMag = 0.0;
      }
    });
    _enqueuePersist();
    await _persistQueue;
  }

  Future<void> _startSession() async {
    if (_active || _stopping) return;

    final hasGps = await _ensureLocationPermission();
    final bgService = FlutterBackgroundService();
    if (!await bgService.isRunning()) {
      await bgService.startService();
    }

    if (hasGps) {
      _posSub = Geolocator.getPositionStream(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          distanceFilter: 5,
        ),
      ).listen((pos) {
        if (!mounted) return;
        double addKm = 0.0;
        if (_lastPos != null) {
          addKm = Geolocator.distanceBetween(
                _lastPos!.latitude,
                _lastPos!.longitude,
                pos.latitude,
                pos.longitude,
              ) /
              1000.0;
        }
        _lastPos = pos;
        setState(() {
          _lastLat = pos.latitude;
          _lastLng = pos.longitude;
          _speedKmh = (pos.speed * 3.6).clamp(0.0, 260.0);
          _distanceKm += addKm;
        });
      });
    }

    _accelSub = userAccelerometerEventStream().listen((event) {
      if (!_active || !mounted) return;
      if (!event.x.isFinite || !event.y.isFinite || !event.z.isFinite) return;

      final now = DateTime.now();
      final rawMag = sqrt(
        event.x * event.x + event.y * event.y + event.z * event.z,
      );
      final mag = rawMag < _noiseDeadzone ? 0.0 : rawMag;

      final isSevere = mag >= _vehicle.severeThreshold;
      final isShock = mag >= _vehicle.shockThreshold;
      final status = isSevere
          ? 'Tahadhari Kubwa'
          : isShock
              ? 'Mshtuko Umehisiwa'
              : 'Salama';

      var persist = false;
      final canLog = isShock &&
          (_lastShockLoggedAt == null ||
              now.difference(_lastShockLoggedAt!) >= _shockCooldown);

      setState(() {
        _latestMag = mag;
        _shockStatus = status;
        if (canLog) {
          _lastShockLoggedAt = now;
          final ts = now.toIso8601String();
          _lockedEvents.insert(
            0,
            LogEntry(
              category: 'locked_event',
              vehicle: _vehicle.label,
              timestamp: ts,
              magnitude: mag,
              distanceKm: _distanceKm,
              speedKmh: _speedKmh,
              latitude: _lastLat,
              longitude: _lastLng,
              sha256Hash: _computeHash(
                category: 'locked_event',
                vehicle: _vehicle.label,
                ts: ts,
                mag: mag,
                dist: _distanceKm,
                speed: _speedKmh,
                lat: _lastLat,
                lng: _lastLng,
              ),
            ),
          );
          persist = true;
        }
      });

      if (isSevere) _triggerEmergencyAlarm();
      if (persist) _enqueuePersist();
    });

    setState(() {
      _active = true;
      _shockStatus = 'Inafuatilia';
    });
  }

  Future<void> _stopSession() async {
    if (!_active || _stopping) return;
    _stopping = true;
    _stopEmergencyAlarm();

    try {
      await _accelSub?.cancel();
      await _posSub?.cancel();
      _accelSub = null;
      _posSub = null;
      _lastPos = null;
      FlutterBackgroundService().invoke('stopService');

      final ts = DateTime.now().toIso8601String();
      _normalLogs24h.insert(
        0,
        LogEntry(
          category: 'normal_24h',
          vehicle: _vehicle.label,
          timestamp: ts,
          magnitude: _latestMag,
          distanceKm: _distanceKm,
          speedKmh: _speedKmh,
          latitude: _lastLat,
          longitude: _lastLng,
          sha256Hash: _computeHash(
            category: 'normal_24h',
            vehicle: _vehicle.label,
            ts: ts,
            mag: _latestMag,
            dist: _distanceKm,
            speed: _speedKmh,
            lat: _lastLat,
            lng: _lastLng,
          ),
        ),
      );

      if (!mounted) return;
      setState(() {
        _active = false;
        _speedKmh = 0.0;
        _shockStatus = 'Imesimamishwa';
      });
      _enqueuePersist();
      await _persistQueue;
    } finally {
      _stopping = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 2,
      child: Builder(
        builder: (tabContext) {
          final hasLogs =
              _normalLogs24h.isNotEmpty || _lockedEvents.isNotEmpty;
          return Scaffold(
            appBar: AppBar(
              title: const Text('Metusela App (v4.0)'),
              actions: [
                PopupMenuButton<String>(
                  icon: const Icon(Icons.ios_share),
                  enabled: hasLogs,
                  onSelected: _exportFiles,
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 'json', child: Text('Export JSON')),
                    PopupMenuItem(value: 'csv', child: Text('Export CSV')),
                  ],
                ),
                IconButton(
                  onPressed: _openSettingsDialog,
                  icon: const Icon(Icons.tune),
                ),
                IconButton(
                  onPressed:
                      hasLogs ? () => _confirmAndDeleteLogs(tabContext) : null,
                  icon: const Icon(Icons.delete_outline),
                ),
              ],
              bottom: TabBar(
                tabs: [
                  Tab(text: 'Mwendo (${_normalLogs24h.length})'),
                  Tab(text: 'Yaliyofungwa (${_lockedEvents.length})'),
                ],
              ),
            ),
            body: Stack(
              fit: StackFit.expand,
              children: [
                Image.asset(
                  'InShot_20261010_162830834.jpg',
                  fit: BoxFit.cover,
                  alignment: Alignment.topCenter,
                  errorBuilder: (_, __, ___) =>
                      Container(color: const Color(0xFF10161A)),
                ),
                Container(color: Colors.black.withValues(alpha: 0.62)),
                Column(
                  children: [
                    if (_alarmActive)
                      Material(
                        color: Colors.red.shade700,
                        child: ListTile(
                          leading: const Icon(Icons.warning, color: Colors.white),
                          title: const Text(
                            'TAHADHARI KUBWA!',
                            style: TextStyle(color: Colors.white),
                          ),
                          subtitle: Row(
                            children: [
                              TextButton(
                                onPressed: _sendSmsIntent,
                                child: const Text(
                                  'SMS',
                                  style: TextStyle(color: Colors.white),
                                ),
                              ),
                              TextButton(
                                onPressed: _callEmergencyPhone,
                                child: const Text(
                                  'PIGA SIMU',
                                  style: TextStyle(color: Colors.white),
                                ),
                              ),
                            ],
                          ),
                          trailing: TextButton(
                            onPressed: _stopEmergencyAlarm,
                            child: const Text(
                              'ZIMA',
                              style: TextStyle(color: Colors.white),
                            ),
                          ),
                        ),
                      ),
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: Card(
                        color: Colors.black.withValues(alpha: 0.45),
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${_vehicle.label} | $_shockStatus',
                                style: const TextStyle(color: Colors.white),
                              ),
                              Text(
                                'Mag: ${_latestMag.toStringAsFixed(2)} m/s² | Spidi: ${_speedKmh.toStringAsFixed(1)} km/h',
                                style: const TextStyle(color: Colors.white),
                              ),
                              Text(
                                'Umbali (GPS): ${_distanceKm.toStringAsFixed(3)} km',
                                style: const TextStyle(color: Colors.white),
                              ),
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      'GPS: ${_lastLat?.toStringAsFixed(5) ?? "-"}, ${_lastLng?.toStringAsFixed(5) ?? "-"}',
                                      style: const TextStyle(
                                        color: Colors.white70,
                                      ),
                                    ),
                                  ),
                                  if (_lastLat != null && _lastLng != null)
                                    TextButton(
                                      onPressed: _openMaps,
                                      child: const Text('Ramani'),
                                    ),
                                ],
                              ),
                              const SizedBox(height: 8),
                              Row(
                                children: [
                                  Expanded(
                                    child: FilledButton(
                                      onPressed: (_active || _stopping)
                                          ? null
                                          : _startSession,
                                      child: const Text('START'),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: OutlinedButton(
                                      onPressed: (!_active || _stopping)
                                          ? null
                                          : _stopSession,
                                      style: OutlinedButton.styleFrom(
                                        foregroundColor: Colors.white,
                                        side: const BorderSide(
                                          color: Colors.white70,
                                        ),
                                      ),
                                      child: const Text('SIMAMISHA'),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    Expanded(
                      child: TabBarView(
                        children: [
                          _LogList(
                            entries: _normalLogs24h,
                            emptyText: 'Hakuna rekodi ya saa 24 bado.',
                            verifyEntry: _verifyEntry,
                          ),
                          _LogList(
                            entries: _lockedEvents,
                            emptyText: 'Hakuna tukio lililofungwa bado.',
                            verifyEntry: _verifyEntry,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _LogList extends StatelessWidget {
  final List<LogEntry> entries;
  final String emptyText;
  final bool Function(LogEntry) verifyEntry;

  const _LogList({
    required this.entries,
    required this.emptyText,
    required this.verifyEntry,
  });

  @override
  Widget build(BuildContext context) {
    if (entries.isEmpty) {
      return Center(
        child: Text(emptyText, style: const TextStyle(color: Colors.white)),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      itemCount: entries.length,
      itemBuilder: (context, index) {
        final item = entries[index];
        final valid = verifyEntry(item);
        return Card(
          color: Colors.black.withValues(alpha: 0.52),
          margin: const EdgeInsets.only(bottom: 8),
          child: ListTile(
            title: Text(
              '[${item.vehicle}] Mag: ${item.magnitude.toStringAsFixed(2)} | ${item.speedKmh.toStringAsFixed(1)} km/h | ${item.distanceKm.toStringAsFixed(3)} km',
              style: const TextStyle(color: Colors.white),
            ),
            subtitle: Text(
              '${item.timestamp}\nGPS: ${item.latitude ?? "-"}, ${item.longitude ?? "-"}\nIntegrity: ${valid ? "VALID" : "TAMPERED"}\nSHA-256: ${item.sha256Hash}',
              style: TextStyle(
                color: valid ? Colors.white70 : Colors.redAccent.shade100,
              ),
            ),
          ),
        );
      },
    );
  }
}
