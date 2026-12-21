import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/src/mcp/jsonrpc.dart';
import 'package:bao_agent/src/mcp/transports.dart';
import 'package:baocode/cua/cua_driver_io.dart';
import 'package:baocode/cua/hud_planner.dart';
import 'package:baocode/cua/hud_process.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/models/model_runtime.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _Runtime implements HudProcess {
  _Runtime(this.child);
  final Process child;
  @override
  Stream<Map<String, dynamic>> get events => child.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .map((e) => jsonDecode(e) as Map<String, dynamic>);
  @override
  void write(Map<String, Object?> command) =>
      child.stdin.writeln(jsonEncode(command));
  @override
  void close() => child.kill();
}

void main() {
  final runtime = Platform.environment['MM_TEST_OSD_RUNTIME'];
  test(
    'chat connects to the staged OpenSkydive server over stdio',
    () async {
      final root = p.absolute(runtime!);
      final config = openSkydiveConfig(
        executableDir: Platform.isWindows
            ? p.dirname(root)
            : p.join(p.dirname(p.dirname(root)), 'MacOS'),
        os: Platform.operatingSystem,
        version: Platform.operatingSystemVersion,
      )!;
      final command = config['command'] as String;
      final args = config['args'] as List<String>;
      if (Platform.isWindows) {
        expect(File(p.join(root, 'vcruntime140.dll')).existsSync(), isTrue);
        final health = await Process.run(command, [...args, '--check-native']);
        expect(health.exitCode, 0, reason: health.stderr.toString());
        expect(jsonDecode(health.stdout as String)['ok'], isTrue);
      }
      final cwd = Directory.systemTemp.createTempSync('项目 测试 ');
      addTearDown(() => cwd.deleteSync(recursive: true));
      final transport = StdioTransport(
        command: command,
        arguments: args,
        environment: Platform.environment,
        workingDirectory: cwd.path,
      );
      addTearDown(transport.close);
      final peer = JsonRpcPeer(transport.send);
      transport.messages.listen(
        peer.receive,
        onDone: () => peer.close(transport.detail),
      );
      await transport.start();
      await peer.request('initialize', {
        'protocolVersion': '2025-06-18',
        'capabilities': {},
        'clientInfo': {'name': 'test', 'version': '1.0'},
      });
      await peer.notify('notifications/initialized');
      final list = await peer.request('tools/list', {});
      final tools = (list['tools'] as List).cast<Map>();
      expect(
        tools.map((tool) => tool['name']),
        containsAll(['observe', 'act']),
      );
    },
    skip: runtime == null
        ? 'Set MM_TEST_OSD_RUNTIME to a staged runtime.'
        : false,
  );
  test(
    'bundled planner uses Morning Mist proxy and selected chat model',
    () async {
      // Flutter's default mock returns 400 even for the local fixture.
      final overrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = overrides);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final original = ModelProviders.current;
      final provider = ModelProvider(
        id: 'fixture',
        name: 'Test',
        baseUrl: 'http://127.0.0.1:${server.port}',
        models: const [ProviderModel(id: 'test-vision')],
      );
      ModelProviders.current = ModelProviders.memory(providers: [provider]);
      addTearDown(() async {
        await stopModelProxy();
        ModelProviders.current.dispose();
        ModelProviders.current = original;
        await server.close(force: true);
      });
      final calls = <String>[];
      server.listen((req) async {
        final payload = jsonDecode(await utf8.decodeStream(req)) as Map;
        calls.add(payload['model'] as String);
        final out = req.response;
        out.headers.contentType = ContentType('text', 'event-stream');
        for (final event in [
          {
            'type': 'message_start',
            'message': {
              'id': 'id',
              'model': 'test-vision',
              'role': 'assistant',
              'type': 'message',
              'content': [],
              'usage': {'input_tokens': 10, 'output_tokens': 0},
            },
          },
          {
            'type': 'content_block_start',
            'index': 0,
            'content_block': {'type': 'text', 'text': ''},
          },
          {
            'type': 'content_block_delta',
            'index': 0,
            'delta': {'type': 'text_delta', 'text': 'fixture result'},
          },
          {'type': 'content_block_stop', 'index': 0},
          {
            'type': 'message_delta',
            'delta': {'stop_reason': 'end_turn'},
            'usage': {'output_tokens': 3},
          },
          {'type': 'message_stop'},
        ]) {
          out.write('event: ${event["type"]}\ndata: ${jsonEncode(event)}\n\n');
        }
        await out.close();
      });
      final planner = HudPlanner(
        start: () async {
          final node = Platform.isWindows
              ? p.join(runtime!, 'node.exe')
              : p.join(runtime!, '..', '..', 'Helpers', 'openskydive-node');
          final child = await Process.start(node, [
            '--no-addons',
            p.join(runtime, 'morning-mist.mjs'),
            '--hud',
          ]);
          unawaited(child.stderr.drain<void>());
          return _Runtime(child);
        },
      );
      addTearDown(planner.dispose);
      final done = Completer<void>();
      planner.addListener(() {
        if (!planner.running && !done.isCompleted) done.complete();
      });
      planner.send(hudModels().single, 'Say fixture result');
      await done.future.timeout(const Duration(seconds: 15));
      expect(planner.output, 'fixture result');
      expect(calls, ['test-vision']);
    },
    skip: runtime == null
        ? 'Set MM_TEST_OSD_RUNTIME to a staged runtime.'
        : false,
  );
}
