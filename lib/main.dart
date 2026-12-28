import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sensors_plus/sensors_plus.dart';

void main() {
  runApp(const MetuselaApp());
}

class MetuselaApp extends StatelessWidget {
  const MetuselaApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Metusela App',
      theme: ThemeData.dark(),
      home: const CoPilotHome(),
    );
  }
}

class CoPilotHome extends StatefulWidget {
  const CoPilotHome({super.key});

  @override
  State<CoPilotHome> createState() => _CoPilotHomeState();
}

class _CoPilotHomeState extends State<CoPilotHome> {
  static const String sampleMotionLog =
      'saa 6:30 hadi saa 8:00 mwendo ni 1km kwa saa';

  bool active = false;
  String lastHash = 'Hakuna tukio bado';
  double lastMagnitude = 0.0;
  String shockStatus = 'Utulivu';

  StreamSubscription<AccelerometerEvent>? _accelSub;
  DateTime? _segmentStart;
  double _segmentDistanceKm = 0.0;
  DateTime? _lastSampleTime;
  bool _segmentHasIncident = false;

  List<String> _normalLogs24h = [];
  List<String> _incidentLogs = [];

  @override
  void initState() {
    super.initState();
    _loadAndPruneLogs();
  }

  Future<File> _normalLogFile() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}/metusela_motion_24h.txt');
  }

  Future<File> _incidentLogFile() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}/metusela_incidents_locked.txt');
  }

  Future<void> _loadAndPruneLogs() async {
    try {
      final normalFile = await _normalLogFile();
      final keptNormal = <String>[];

      if (await normalFile.exists()) {
        final lines = await normalFile.readAsLines();
        final cutoff = DateTime.now().subtract(const Duration(hours: 24));

        for (final line in lines) {
          final parts = line.split('|');
          if (parts.length == 2) {
            final ts = DateTime.tryParse(parts[0]);
            if (ts != null && ts.isAfter(cutoff)) {
              keptNormal.add(line);
            }
          }
        }
        await normalFile.writeAsString(
          keptNormal.isEmpty ? '' : '${keptNormal.join('\n')}\n',
        );
      }

      final incidentFile = await _incidentLogFile();
      final incidents = <String>[];
      if (await incidentFile.exists()) {
        final lines = await incidentFile.readAsLines();
        for (final line in lines) {
          final parts = line.split('|');
          if (parts.length == 2) {
            incidents.add(parts[1]);
          }
        }
      }

      if (mounted) {
        setState(() {
          _normalLogs24h = keptNormal
              .map((e) => e.split('|')[1])
              .toList()
              .reversed
              .toList();
          _incidentLogs = incidents.reversed.toList();
        });
      }
    } catch (_) {}
  }

  String _fmtClock(DateTime dt) {
    final h = dt.hour.toString().padLeft(2, '0');
    final m = dt.minute.toString().padLeft(2, '0');
    return 'saa $h:$m';
  }

  void _updateHash(String eventTag) {
    final payload =
        '${DateTime.now().toIso8601String()}|active=$active|mag=${lastMagnitude.toStringAsFixed(2)}|locked=$_segmentHasIncident|$eventTag';
    lastHash = sha256.convert(utf8.encode(payload)).toString().substring(0, 16);
  }

  Future<void> _saveSegmentLog(
    DateTime start,
    DateTime end,
    double distKm,
    bool hasIncident,
    String hash,
  ) async {
    final hours = max(end.difference(start).inSeconds / 3600.0, 0.01);
    final speedKmh = (distKm / hours).toStringAsFixed(1);
    final distStr = distKm.toStringAsFixed(2);

    final baseText =
        '${_fmtClock(start)} hadi ${_fmtClock(end)} mwendo ni ${speedKmh}km kwa saa (${distStr}km)';
    final entry = '${end.toIso8601String()}|$baseText [hash:$hash]';

    if (hasIncident) {
      final incFile = await _incidentLogFile();
      await incFile.writeAsString(
        '${end.toIso8601String()}|[IMEHIFADHIWA - UCHUNGUZI] $baseText [hash:$hash]\n',
        mode: FileMode.append,
      );
    } else {
      final normFile = await _normalLogFile();
      await normFile.writeAsString('$entry\n', mode: FileMode.append);
    }

    await _loadAndPruneLogs();
  }

  Future<void> _toggleTrip() async {
    if (!active) {
      final now = DateTime.now();
      setState(() {
        active = true;
        _segmentStart = now;
        _lastSampleTime = now;
        _segmentDistanceKm = 0.0;
        _segmentHasIncident = false;
        shockStatus = 'Inasoma sensor...';
        _updateHash('START');
      });

      _accelSub = accelerometerEventStream().listen((event) {
        final nowSample = DateTime.now();
        final dtSec = _lastSampleTime == null
            ? 0.0
            : nowSample.difference(_lastSampleTime!).inMilliseconds / 1000.0;
        _lastSampleTime = nowSample;
        final rawMag = sqrt(
          event.x * event.x + event.y * event.y + event.z * event.z,
        );
        final mag = rawMag.clamp(0.0, 120.0);
        final rawDelta = (mag - 9.81).abs();
        final delta = rawDelta < 0.35 ? 0.0 : rawDelta;
        if (dt > 0 && dt < 1.0) {
          _distanceKm = (_distanceKm + (delta * 0.0005)).clamp(0.0, 500.0);
        }
        final isShock = delta > 6.5;

        }

        final isShock = delta > 6.5;
        if (mounted) {
          setState(() {
            lastMagnitude = mag;
            if (isShock) {
              _segmentHasIncident = true;
              shockStatus =
                  'TUKIO LIMEHIFADHIWA (${mag.toStringAsFixed(1)} m/s²)';
              _updateHash('INCIDENT_LOCKED');
            } else if (!_segmentHasIncident) {
              shockStatus = 'Kawaida (${mag.toStringAsFixed(1)} m/s²)';
            }
          });
        }
      });
    } else {
      await _accelSub?.cancel();
      _accelSub = null;
      final end = DateTime.now();
      final start = _segmentStart ?? end;
      final dist = _segmentDistanceKm;
      final hadIncident = _segmentHasIncident;

      setState(() {
        active = false;
        shockStatus = hadIncident
            ? 'Imesimama (Tukio limefungwa)'
            : 'Imesimama (Kumbukumbu ya saa 24)';
        _updateHash(hadIncident ? 'STOP_LOCKED' : 'STOP_NORMAL');
      });

      await _saveSegmentLog(start, end, dist, hadIncident, lastHash);
    }
  }

  @override
  void dispose() {
    _accelSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Metusela App — Danger Detector v2')),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(active ? 'HALI: SAFARI INAENDELEA' : 'HALI: IMEZIMWA'),
            const SizedBox(height: 6),
            Text('Sensor: $shockStatus'),
            const SizedBox(height: 6),
            Text('SHA-256 Blackbox: $lastHash'),
            const SizedBox(height: 14),
            ElevatedButton(
              onPressed: _toggleTrip,
              child: Text(active ? 'SIMAMISHA' : 'START'),
            ),
            const SizedBox(height: 14),
            const Text(
              'Matukio Yaliyohifadhiwa (Hayafutwi):',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            SizedBox(
              height: 110,
              child: _incidentLogs.isEmpty
                  ? const Text('Hakuna tukio lililofungwa bado.')
                  : ListView.builder(
                      itemCount: _incidentLogs.length,
                      itemBuilder: (context, i) => Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Text('• ${_incidentLogs[i]}'),
                      ),
                    ),
            ),
            const SizedBox(height: 10),
            const Text(
              'Mwendo wa Kawaida (Hufutwa baada ya saa 24):',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            Expanded(
              child: _normalLogs24h.isEmpty
                  ? const Text('Mfano: $sampleMotionLog')
                  : ListView.builder(
                      itemCount: _normalLogs24h.length,
                      itemBuilder: (context, i) => Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Text('• ${_normalLogs24h[i]}'),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
