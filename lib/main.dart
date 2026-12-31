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
  final String category;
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
        'sha256Hash': sha256Hash,
      };

  factory LogEntry.fromJson(Map<String, dynamic> json) {
    final mag = (json['magnitude'] as num?)?.toDouble() ?? 0.0;
    final dist = (json['distanceKm'] as num?)?.toDouble() ?? 0.0;
    return LogEntry(
      category: (json['category'] as String?) ?? 'normal_24h',
      timestamp: (json['timestamp'] as String?) ?? '',
      magnitude: mag.isFinite ? mag : 0.0,
      distanceKm: dist.isFinite ? dist : 0.0,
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
  static const double _gravity = 9.8;
  static const double _noiseDeadzone = 0.35;
  static const double _shockThreshold = 18.0;
  static const double _severeShockThreshold = 26.0;
  static const double _maxDeltaKm = 0.25;
  static const Duration _shockCooldown = Duration(seconds: 3);

  StreamSubscription<UserAccelerometerEvent>? _accelSub;
  Future<void> _persistQueue = Future.value();

  bool _active = false;
  bool _stopping = false;
  DateTime? _lastSampleTime;
  DateTime? _lastShockLoggedAt;

  double _latestMag = 0.0;
  double _distanceKm = 0.0;
  String _shockStatus = 'Hakuna Kuamuliwa';

  final List<LogEntry> _normalLogs24h = [];
  final List<LogEntry> _lockedEvents = [];

  @override
  void initState() {
    super.initState();
    _loadPersistedLogs();
  }

  @override
  void dispose() {
    final sub = _accelSub;
    _accelSub = null;
    if (sub != null) {
      unawaited(sub.cancel());
    }
    super.dispose();
  }

  Future<File> _logFile() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}/metusela_copilot_logs.json');
  }

  Future<void> _loadPersistedLogs() async {
    try {
      final file = await _logFile();
      if (!await file.exists()) return;
      final raw = await file.readAsString();
      if (raw.trim().isEmpty) return;

      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;

      final normalRaw = decoded['normal_24h'];
      final lockedRaw = decoded['locked_events'];
      final cutoff = DateTime.now().subtract(const Duration(hours: 24));

      final loadedNormal = <LogEntry>[];
      if (normalRaw is List) {
        for (final item in normalRaw) {
          if (item is Map<String, dynamic>) {
            final entry = LogEntry.fromJson(item);
            final dt = DateTime.tryParse(entry.timestamp);
            if (dt == null || dt.isAfter(cutoff)) {
              loadedNormal.add(entry);
            }
          }
        }
      }

      final loadedLocked = <LogEntry>[];
      if (lockedRaw is List) {
        for (final item in lockedRaw) {
          if (item is Map<String, dynamic>) {
            loadedLocked.add(LogEntry.fromJson(item));
          }
        }
      }

      if (!mounted) return;
      setState(() {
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
    final snapshotNormal =
        _normalLogs24h.map((e) => e.toJson()).toList(growable: false);
    final snapshotLocked =
        _lockedEvents.map((e) => e.toJson()).toList(growable: false);

    _persistQueue = _persistQueue.then((_) async {
      try {
        final file = await _logFile();
        final payload = jsonEncode({
          'normal_24h': snapshotNormal,
          'locked_events': snapshotLocked,
        });
        await file.writeAsString(payload, flush: true);
      } catch (_) {}
    });
  }

  String _computeHash(String category, String ts, double mag, double dist) {
    final raw =
        '$category|$ts|${mag.toStringAsFixed(4)}|${dist.toStringAsFixed(4)}';
    return sha256.convert(utf8.encode(raw)).toString();
  }

  void _startSession() {
    if (_active || _stopping) return;

    _lastSampleTime = DateTime.now();
    _accelSub = userAccelerometerEventStream().listen(
      (event) {
        if (!_active || !mounted) return;
        if (!event.x.isFinite || !event.y.isFinite || !event.z.isFinite) {
          return;
        }

        final now = DateTime.now();
        final dtSec = _lastSampleTime == null
            ? 0.02
            : (now.difference(_lastSampleTime!).inMilliseconds / 1000.0)
                .clamp(0.005, 0.5);
        _lastSampleTime = now;

        final rawMag = sqrt(
          event.x * event.x + event.y * event.y + event.z * event.z,
        );
        final mag = rawMag < _noiseDeadzone ? 0.0 : rawMag;

        final deltaKm = mag == 0.0
            ? 0.0
            : ((mag / _gravity) * dtSec * 0.001).clamp(0.0, _maxDeltaKm);

        String status;
        if (mag >= _severeShockThreshold) {
          status = 'Tahadhari Kubwa';
        } else if (mag >= _shockThreshold) {
          status = 'Mshtuko Umehisiwa';
        } else {
          status = 'Salama';
        }

        var shouldPersist = false;
        final canLogShock = mag >= _shockThreshold &&
            (_lastShockLoggedAt == null ||
                now.difference(_lastShockLoggedAt!) >= _shockCooldown);

        setState(() {
          _latestMag = mag;
          _distanceKm += deltaKm;
          _shockStatus = status;

          if (canLogShock) {
            _lastShockLoggedAt = now;
            final ts = now.toIso8601String();
            final entry = LogEntry(
              category: 'locked_event',
              timestamp: ts,
              magnitude: mag,
              distanceKm: _distanceKm,
              sha256Hash: _computeHash('locked_event', ts, mag, _distanceKm),
            );
            _lockedEvents.insert(0, entry);
            shouldPersist = true;
          }
        });

        if (shouldPersist) {
          _enqueuePersist();
        }
      },
      onError: (_) {
        if (!mounted) return;
        setState(() {
          _shockStatus = 'Hitilafu ya Sensor';
        });
      },
    );

    setState(() {
      _active = true;
      _shockStatus = 'Inafuatilia';
    });
  }

  Future<void> _stopSession() async {
    if (!_active || _stopping) return;
    _stopping = true;

    try {
      final sub = _accelSub;
      _accelSub = null;
      if (sub != null) {
        await sub.cancel();
      }

      final ts = DateTime.now().toIso8601String();
      final entry = LogEntry(
        category: 'normal_24h',
        timestamp: ts,
        magnitude: _latestMag,
        distanceKm: _distanceKm,
        sha256Hash: _computeHash('normal_24h', ts, _latestMag, _distanceKm),
      );

      if (!mounted) return;
      setState(() {
        _active = false;
        _shockStatus = 'Imesimamishwa';
        _normalLogs24h.insert(0, entry);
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
        body: Stack(
          fit: StackFit.expand,
          children: [
            Image.asset(
              'InShot_20261010_162830834.jpg',
              fit: BoxFit.cover,
              alignment: Alignment.topCenter,
              errorBuilder: (_, __, ___) => Container(
                color: const Color(0xFF10161A),
              ),
            ),
            Container(
              color: Colors.black.withValues(alpha: 0.62),
            ),
            Column(
              children: [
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
                            'Hali: $_shockStatus',
                            style: const TextStyle(color: Colors.white),
                          ),
                          Text(
                            'Magnitude: ${_latestMag.toStringAsFixed(2)} m/s²',
                            style: const TextStyle(color: Colors.white),
                          ),
                          Text(
                            'Umbali (makadirio): ${_distanceKm.toStringAsFixed(3)} km',
                            style: const TextStyle(color: Colors.white),
                          ),
                          const SizedBox(height: 10),
                          Row(
                            children: [
                              Expanded(
                                child: FilledButton(
                                  onPressed:
                                      (_active || _stopping) ? null : _startSession,
                                  child: const Text('START'),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: OutlinedButton(
                                  onPressed:
                                      (!_active || _stopping) ? null : _stopSession,
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: Colors.white,
                                    side: const BorderSide(color: Colors.white70),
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
                      ),
                      _LogList(
                        entries: _lockedEvents,
                        emptyText: 'Hakuna tukio lililofungwa bado.',
                      ),
                    ],
                  ),
                ),
              ],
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

  const _LogList({
    required this.entries,
    required this.emptyText,
  });

  @override
  Widget build(BuildContext context) {
    if (entries.isEmpty) {
      return Center(
        child: Text(
          emptyText,
          style: const TextStyle(color: Colors.white),
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      itemCount: entries.length,
      itemBuilder: (context, index) {
        final item = entries[index];
        return Card(
          color: Colors.black.withValues(alpha: 0.52),
          margin: const EdgeInsets.only(bottom: 8),
          child: ListTile(
            title: Text(
              'Mag: ${item.magnitude.toStringAsFixed(2)} | Dist: ${item.distanceKm.toStringAsFixed(3)} km',
              style: const TextStyle(color: Colors.white),
            ),
            subtitle: Text(
              '${item.timestamp}\nSHA-256: ${item.sha256Hash}',
              style: const TextStyle(color: Colors.white70),
            ),
          ),
        );
      },
    );
  }
}
