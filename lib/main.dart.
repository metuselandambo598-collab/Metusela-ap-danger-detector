import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';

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
  bool active = false;
  String lastHash = 'Hakuna tukio bado';

  void _toggleTrip() {
    setState(() {
      active = !active;
      final payload = '${DateTime.now().toIso8601String()}|active=$active';
      lastHash = sha256.convert(utf8.encode(payload)).toString().substring(0, 16);
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Metusela App — Danger Detector')),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(active ? 'HALI: SAFARI INAENDELEA' : 'HALI: IMEZIMWA'),
            const SizedBox(height: 12),
            Text('SHA-256 Blackbox: $lastHash'),
            const SizedBox(height: 24),
            ElevatedButton(
              onPressed: _toggleTrip,
              child: Text(active ? 'SIMAMISHA' : 'START'),
            ),
          ],
        ),
      ),
    );
  }
}
