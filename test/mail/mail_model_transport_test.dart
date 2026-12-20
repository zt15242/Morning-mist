import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/mail/mail_model.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('mail model sends actual conversation roles and scoped evidence without tools', () async {
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final previous = ModelProviders.current;
    addTearDown(() async {
      ModelProviders.current = previous;
      await server.close(force: true);
    });
    final provider = ModelProvider(
      id: 'mailtest',
      name: 'Mail Test',
      baseUrl: 'http://127.0.0.1:${server.port}',
      models: const [ProviderModel(id: 'mail-test-model')],
    );
    ModelProviders.current = ModelProviders.memory(providers: [provider]);
    await ModelProviders.current.setKey(provider.id, 'local-test-only');
    final received = <Map<String, dynamic>>[];
    final first = Completer<void>();
    final chunks = <String>[];
    server.listen((request) async {
      received.add(
        jsonDecode(await utf8.decoder.bind(request).join())
            as Map<String, dynamic>,
      );
      final out = request.response;
      out.bufferOutput = false;
      out.headers.contentType = ContentType(
        'text',
        'event-stream',
        charset: 'utf-8',
      );
      for (final event in [
        {
          'type': 'message_start',
          'message': {
            'id': 'msg_test',
            'type': 'message',
            'role': 'assistant',
            'model': 'mail-test-model',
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
          'delta': {'type': 'text_delta', 'text': 'model '},
        },
        {
          'type': 'content_block_delta',
          'index': 0,
          'delta': {'type': 'text_delta', 'text': 'response'},
        },
        {'type': 'content_block_stop', 'index': 0},
        {
          'type': 'message_delta',
          'delta': {'stop_reason': 'end_turn'},
          'usage': {'output_tokens': 2},
        },
        {'type': 'message_stop'},
      ]) {
        out.write('event: ${event['type']}\ndata: ${jsonEncode(event)}\n\n');
        if (event['delta'] case {'text': 'model '}) {
          await out.flush();
          await first.future.timeout(const Duration(seconds: 5));
        }
      }
      await out.close();
    });
    final cancel = Completer<void>();
    addTearDown(cancel.complete);
    final answer = await askMailModel(
      session: 'mail-test',
      system: 'Read only.',
      prompt: jsonEncode({
        'messages': [
          {'role': 'user', 'content': 'Subject: test\nBody: Apex failure'},
          {'role': 'assistant', 'content': 'initial response'},
          {'role': 'user', 'content': 'How can I verify it?'},
        ],
        'projectEvidence': {
          'sourceExcerpts': ['Example.cls:2'],
        },
      }),
      cancel: cancel.future,
      onDelta: (chunk) {
        chunks.add(chunk);
        if (!first.isCompleted) first.complete();
      },
    ).timeout(const Duration(seconds: 10));
    expect(chunks, ['model ', 'response']);
    expect(answer, 'model response');
    final payload = received.single;
    expect(payload['tools'] ?? [], isEmpty);
    final messages = payload['messages'] as List;
    expect(messages.map((row) => row['role']), ['user', 'assistant', 'user']);
    expect(jsonEncode(messages.first), contains('Apex failure'));
    expect(jsonEncode(messages.first), contains('Example.cls:2'));
    expect(jsonEncode(messages.last), contains('How can I verify it?'));
  });
}
