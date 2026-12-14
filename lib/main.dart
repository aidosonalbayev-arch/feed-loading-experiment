// Research experiment: remote SQL (Supabase/PostgreSQL via REST) = Prototype A
//                      local NoSQL cache (Hive)                    = Prototype B
// Measures, for each run: time from starting the feed load until the first
// frame with the feed is drawn (load_ms), split into data retrieval and rendering.

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:hive/hive.dart';
import 'package:http/http.dart' as http;

// ---- 1. Paste your Supabase values here (Project Settings -> API) ----
const supabaseUrl = 'https://xblgdsqvjgrlolqzccax.supabase.co';
const supabaseAnonKey = 'YOUR-ANON-PUBLIC-KEY';
// -----------------------------------------------------------------------

const runsPerPrototype = 50; // measured runs per prototype
const warmupRuns = 3; // discarded runs per prototype
const boxName = 'feed_cache';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Hive files live in the app's own private storage on the phone
  // (no path_provider needed).
  final dir = Directory('${Directory.systemTemp.path}/hive_feed');
  await dir.create(recursive: true);
  Hive.init(dir.path);
  runApp(
    const MaterialApp(
      debugShowCheckedModeBanner: false,
      home: ExperimentPage(),
    ),
  );
}

class ExperimentPage extends StatefulWidget {
  const ExperimentPage({super.key});

  @override
  State<ExperimentPage> createState() => _ExperimentPageState();
}

class _ExperimentPageState extends State<ExperimentPage> {
  List<dynamic> items = [];
  String status = 'Ready. Step 1: press "Prepare cache".';
  bool running = false;
  final StringBuffer csv = StringBuffer(
    'prototype,run,order,load_ms,retrieval_ms,render_ms,items\n',
  );

  Uri get feedUri =>
      Uri.parse('$supabaseUrl/rest/v1/feed_items?select=*&order=id');

  Map<String, String> get headers => {
    'apikey': supabaseAnonKey,
    'Authorization': 'Bearer $supabaseAnonKey',
  };

  // Prototype A: query the remote SQL database (new connection every run).
  Future<List<dynamic>> fetchRemote() async {
    final client = http.Client();
    try {
      final res = await client.get(feedUri, headers: headers);
      if (res.statusCode != 200) {
        throw Exception('HTTP ${res.statusCode}: ${res.body}');
      }
      return jsonDecode(res.body) as List<dynamic>;
    } finally {
      client.close();
    }
  }

  // Prototype B: read the local NoSQL cache from disk (box reopened every run,
  // so the data is not simply kept in memory).
  Future<List<dynamic>> readCache() async {
    final box = await Hive.openBox<String>(boxName);
    final raw = box.get('feed');
    await box.close();
    if (raw == null) {
      throw Exception('Cache is empty: press "Prepare cache" first.');
    }
    return jsonDecode(raw) as List<dynamic>;
  }

  Future<void> prepareCache() async {
    setState(() => status = 'Downloading feed into the local cache...');
    try {
      final data = await fetchRemote();
      final box = await Hive.openBox<String>(boxName);
      await box.put('feed', jsonEncode(data));
      await box.close();
      setState(
        () => status =
            'Cache ready: ${data.length} items. Step 2: press "Run experiment".',
      );
    } catch (e) {
      setState(() => status = 'Error: $e');
    }
  }

  Future<Map<String, int>> measureOnce(String prototype) async {
    // Start every run from an empty screen.
    setState(() => items = []);
    await WidgetsBinding.instance.endOfFrame;

    final sw = Stopwatch()..start();
    final data = prototype == 'A' ? await fetchRemote() : await readCache();
    final retrievalUs = sw.elapsedMicroseconds;

    setState(() => items = data);
    await WidgetsBinding.instance.endOfFrame; // first frame with the feed
    final totalUs = sw.elapsedMicroseconds;
    sw.stop();

    return {'load': totalUs, 'retrieval': retrievalUs, 'count': data.length};
  }

  String ms(int microseconds) => (microseconds / 1000).toStringAsFixed(1);

  Future<void> runExperiment() async {
    setState(() => running = true);
    var failures = 0;
    try {
      // Make sure the local cache exists before measuring B.
      try {
        await readCache();
      } catch (_) {
        await prepareCache();
        await readCache(); // still empty -> error is shown below
      }

      for (final p in ['A', 'B']) {
        for (var i = 0; i < warmupRuns; i++) {
          setState(() => status = 'Warm-up $p ${i + 1}/$warmupRuns');
          await measureOnce(p);
        }
      }

      // 50 A + 50 B in random order.
      final order = <String>[
        for (var i = 0; i < runsPerPrototype; i++) ...['A', 'B'],
      ]..shuffle(Random());
      final counter = {'A': 0, 'B': 0};

      for (var k = 0; k < order.length; k++) {
        final p = order[k];
        counter[p] = counter[p]! + 1;
        setState(() => status = 'Run ${k + 1}/${order.length} (prototype $p)');
        // A single network glitch must not stop the whole experiment:
        // retry the run up to 3 times and log every failure.
        Map<String, int>? r;
        for (var attempt = 1; attempt <= 3 && r == null; attempt++) {
          try {
            r = await measureOnce(p);
          } catch (e) {
            failures++;
            debugPrint('FAILED run $p ${counter[p]} attempt $attempt: $e');
            await Future.delayed(const Duration(seconds: 2));
          }
        }
        if (r == null) {
          csv.writeln('$p,${counter[p]},${k + 1},,,,failed');
          continue;
        }
        final line =
            '$p,${counter[p]},${k + 1},${ms(r['load']!)},'
            '${ms(r['retrieval']!)},${ms(r['load']! - r['retrieval']!)},'
            '${r['count']}';
        csv.writeln(line);
        debugPrint('CSV $line');
        await Future.delayed(const Duration(milliseconds: 500));
      }
      setState(
        () => status =
            'Done! Failed attempts: $failures. Step 3: press "Copy CSV".',
      );
    } catch (e) {
      setState(() => status = 'Error: $e');
    } finally {
      setState(() => running = false);
    }
  }

  Future<void> copyCsv() async {
    await Clipboard.setData(ClipboardData(text: csv.toString()));
    debugPrint(
      '===== FULL CSV START =====\n${csv.toString()}===== FULL CSV END =====',
    );
    setState(() => status = 'CSV copied (also printed in the terminal).');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Feed loading experiment')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(8),
            child: Text(status, textAlign: TextAlign.center),
          ),
          Wrap(
            spacing: 8,
            children: [
              ElevatedButton(
                onPressed: running ? null : prepareCache,
                child: const Text('Prepare cache'),
              ),
              ElevatedButton(
                onPressed: running ? null : runExperiment,
                child: const Text('Run experiment'),
              ),
              ElevatedButton(
                onPressed: running ? null : copyCsv,
                child: const Text('Copy CSV'),
              ),
            ],
          ),
          const Divider(),
          Expanded(
            child: ListView.builder(
              itemCount: items.length,
              itemBuilder: (context, i) {
                final item = items[i] as Map<String, dynamic>;
                return ListTile(
                  leading: CircleAvatar(child: Text('${item['id']}')),
                  title: Text('${item['title']}'),
                  subtitle: Text(
                    '${item['author']} · ${item['likes']} likes\n'
                    '${item['body']}',
                  ),
                  isThreeLine: true,
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
