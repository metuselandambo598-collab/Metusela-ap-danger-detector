import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sensors_plus/sensors_plus.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MetuselaApp());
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

class LogEntry {
  final String category; // 'normal_24h' | 'locked_event'
  final String timestamp;
  final double magnitude;
  final double distanceKm;
  final String sha256Hash;

  const LogEntry({
    required this.category,
    required this.timestamp,
    required this.magnitude,
    required this.distanceKm,
    required this.sha256Hash,
  });

  Map<String, dynamic> toJson() => {
        'category': category,
        'timestamp': timestamp,
        'magnitude': magnitude,
        'distanceKm': distanceKm,
        'sha256': sha256Hash,
      };

  factory LogEntry.fromJson(Map<String, dynamic> json) => LogEntry(
        category: json['category'] as String? ?? 'normal_24h',
        timestamp: json['timestamp'] as String? ?? '',
        magnitude: (json['magnitude'] as num?)?.toDouble() ?? 0.0,
        distanceKm: (json['distanceKm'] as num?)?.toDouble() ?? 0.0,
        sha256Hash: json['sha256'] as String? ?? '',
      );
}

class CoPilotHomePage extends StatefulWidget {
  const CoPilotHomePage({super.key});

  @override
  State<CoPilotHomePage> createState() => _CoPilotHomePageState();
}

class _CoPilotHomePageState extends State<CoPilotHomePage> {
  StreamSubscription<AccelerometerEvent>? _accelSub;

  bool _active = false;
  DateTime? _lastSampleTime;

  double _latestMag = 0.0;
  double _distanceKm = 0.0;
  double _normalDeltaSum = 0.0;
  int _normalSamples = 0;
  String _shockStatus = 'Salama';

  final List<LogEntry> _normalLogs24h = [];
  final List<LogEntry> _lockedEvents = [];

  static const double _gravity = 9.81;
  static const double _deadzone = 0.35;
  static const double _shockDeltaThreshold = 6.5;
  static const double _minMag = 0.0;
  static const double _maxMag = 120.0;
  static const double _maxDistanceKm = 500.0;

  @override
  void initState() {
    super.initState();
    _loadSavedLogs();
  }

  Future<File> _logFile() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}/metusela_blackbox_v2_1.json');
  }

  Future<void> _loadSavedLogs() async {
    try {
      final file = await _logFile();
      if (!await file.exists()) return;
      final raw = await file.readAsString();
      if (raw.trim().isEmpty) return;

      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final normalList = (decoded['normal_24h'] as List<dynamic>? ?? [])
          .map((e) => LogEntry.fromJson(e as Map<String, dynamic>))
          .toList();
      final lockedList = (decoded['locked_events'] as List<dynamic>? ?? [])
          .map((e) => LogEntry.fromJson(e as Map<String, dynamic>))
          .toList();

      if (!mounted) return;
      setState(() {
        _normalLogs24h
          ..clear()
          ..addAll(normalList);
        _lockedEvents
          ..clear()
          ..addAll(lockedList);
      });
    } catch (_) {
      // Kama faili halijasomeka, anza na orodha tupu bila kugonga app.
    }
  }

  Future<void> _persistLogs() async {
    final file = await _logFile();
    final payload = jsonEncode({
      'normal_24h': _normalLogs24h.map((e) => e.toJson()).toList(),
      'locked_events': _lockedEvents.map((e) => e.toJson()).toList(),
    });
    await file.writeAsString(payload);
  }

  String _computeHash(String category, DateTime ts, double mag, double dist) {
    final canonical = jsonEncode({
      'category': category,
      'ts': ts.toIso8601String(),
      'mag': mag.toStringAsFixed(4),
      'dist': dist.toStringAsFixed(4),
    });
    return sha256.convert(utf8.encode(canonical)).toString();
  }

  void _startSession() {
    if (_active) return;

    _lastSampleTime = DateTime.now();
    _distanceKm = 0.0;
    _normalDeltaSum = 0.0;
    _normalSamples = 0;

    _accelSub = accelerometerEventStream().listen((event) {
      final now = DateTime.now();
      double dt = 0.0;
      if (_lastSampleTime != null) {
        dt = now.difference(_lastSampleTime!).inMilliseconds / 1000.0;
      }
      _lastSampleTime = now;

      final rawMag = sqrt(
        event.x * event.x + event.y * event.y + event.z * event.z,
      );
      final mag = rawMag.clamp(_minMag, _maxMag);

      final rawDelta = (mag - _gravity).abs();
      final delta = rawDelta < _deadzone ? 0.0 : rawDelta;

      if (dt > 0 && dt < 1.0) {
        _distanceKm = (_distanceKm + (delta * 0.0005)).clamp(0.0, _maxDistanceKm);
      }

      final isShock = delta > _shockDeltaThreshold;

      if (isShock) {
        final entry = LogEntry(
          category: 'locked_event',
          timestamp: now.toIso8601String(),
          magnitude: mag,
          distanceKm: _distanceKm,
          sha256Hash: _computeHash('locked_event', now, mag, _distanceKm),
        );
        _lockedEvents.insert(0, entry);
        unawaited(_persistLogs());
      } else {
        _normalDeltaSum += delta;
        _normalSamples++;
      }

      if (!mounted) return;
      setState(() {
        _latestMag = mag;
        _shockStatus = isShock ? 'Mshtuko Umefungwa' : 'Salama';
      });
    });

    setState(() {
      _active = true;
      _shockStatus = 'Inafuatilia';
    });
  }

  Future<void> _stopSession() async {
    await _accelSub?.cancel();
    _accelSub = null;

    final now = DateTime.now();
    final avgMag = _normalSamples == 0
        ? _latestMag
        : (_normalDeltaSum / _normalSamples).clamp(_minMag, _maxMag);

    final summary = LogEntry(
      category: 'normal_24h',
      timestamp: now.toIso8601String(),
      magnitude: avgMag,
      distanceKm: _distanceKm,
      sha256Hash: _computeHash('normal_24h', now, avgMag, _distanceKm),
    );

    _normalLogs24h.insert(0, summary);
    await _persistLogs();

    if (!mounted) return;
    setState(() {
      _active = false;
      _shockStatus = 'Imesimamishwa';
    });
  }

  @override
  void dispose() {
    unawaited(_accelSub?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Metusela App (v2.1)'),
          bottom: const TabBar(
            tabs: [
              Tab(text: 'Mwendo wa Kawaida'),
              Tab(text: 'Matukio Yaliyohifadhiwa'),
            ],
          ),
        ),
        body: Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(12),
              child: Card(
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Hali: $_shockStatus'),
                      Text('Magnitude: ${_latestMag.toStringAsFixed(2)} m/s²'),
                      Text('Umbali (makadirio): ${_distanceKm.toStringAsFixed(3)} km'),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(
                            child: FilledButton(
                              onPressed: _active ? null : _startSession,
                              child: const Text('START'),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: OutlinedButton(
                              onPressed: _active ? _stopSession : null,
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
                  _LogList(entries: _normalLogs24h, emptyText: 'Hakuna rekodi ya saa 24 bado.'),
                  _LogList(entries: _lockedEvents, emptyText: 'Hakuna tukio lililofungwa bado.'),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _LogList extends StatelessWidget {
  final List<LogEntry> entries;
  final String emptyText;

  const _LogList({required this.entries, required this.emptyText});

  @override
  Widget build(BuildContext context) {
    if (entries.isEmpty) {
      return Center(child: Text(emptyText));
    }
    return ListView.builder(
      itemCount: entries.length,
      itemBuilder: (context, index) {
        final item = entries[index];
        return ListTile(
          title: Text('Mag: ${item.magnitude.toStringAsFixed(2)} | Dist: ${item.distanceKm.toStringAsFixed(3)} km'),
          subtitle: Text(
            '${item.timestamp}\nSHA-256: ${item.sha256Hash.substring(0, 16)}...',
          ),
          isThreeLine: true,
        );
      },
    );
  }
}
