import 'dart:convert';
import 'dart:io';

import 'package:baocode/team_runtime/ledger_identity.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'ledger_message_process.dart' show MessageFixture, MessageBudget;

typedef Json = Map<String, dynamic>;

final class _Authority extends MessageFixture
    implements OfflineRebateAuthority {
  _Authority(super.receiver);
  @override
  String get rebateOwner => 'owner';
  @override
  int rebateEpoch = 1;
}

// Independent human cross-check: net, first tier, second tier, hundredths of
// a cent and rounded cents. These are never linked into the host codec.
const _manual = {
  '阶梯': (12000000, 10000000, 2000000, 26000000, 260000),
  '下界': (9999999, 9999999, 0, 19999998, 200000),
  '临界': (10000000, 10000000, 0, 20000000, 200000),
  '上界': (10000001, 10000000, 1, 20000003, 200000),
  '舍入': (50, 50, 0, 100, 1),
  '同季退款': (10000000, 10000000, 0, 20000000, 200000),
};
Json _answer(Json prompt) {
  final task = MessageTask.values.byName(prompt['step'] as String);
  final body = <String, dynamic>{'sources': prompt['refs']};
  switch (task) {
    case MessageTask.plan:
      body['scope'] = prompt['coverage'];
      body['assignments'] = ['PM', 'BA', 'QA', 'implementation', 'QA', 'PM'];
    case MessageTask.requirements:
      body.addAll({
        'rules': 'quarterNetHalfUp',
        'alternatives': {'A': 'all', 'B': 'progressive'},
        'exceptions': 'D-02:pending',
      });
    case MessageTask.expectation || MessageTask.candidate:
      if (task == MessageTask.candidate) {
        body.addAll({
          'mapping': {
            'uniqueBy': ['customer', 'quarter', 'batch'],
            'duplicate': 'reject',
            'sales': 'readOnly',
            'adjustment': 'approval',
          },
          'changes': 'netThenRound',
          'dependencies': 'decision',
        });
      }
      body[task == MessageTask.candidate ? 'actual' : 'expected'] = {
        for (final e in _manual.entries)
          e.key: {
            'criterion': prompt['samples'][e.key]['criterion'],
            'unit': 'CNY分',
            'precision': 2,
            'result': e.value.$5,
            'excessMinor': e.value.$3,
            'derivation': {
              'netMinor': e.value.$1,
              'baseMinor': e.value.$2,
              'hundredths': e.value.$4,
            },
          },
      };
    case MessageTask.review:
      final c = prompt['candidate'], s = prompt['seal'];
      final m = c['mapping'];
      final unique = m['duplicate'] == 'reject' && m['uniqueBy'].length == 3;
      final rights = m['sales'] == 'readOnly' && m['adjustment'] == 'approval';
      var passed = unique && rights && c['changes'] == 'netThenRound';
      final actual = <String, dynamic>{};
      for (final key in _manual.keys) {
        final row = c['actual'][key], expected = s['expected'][key];
        final d = row['result'] - expected['result'],
            x = row['excessMinor'] - expected['excessMinor'];
        final equal = d == 0 && x == 0;
        passed = passed && equal;
        actual[key] = {
          'criterion': row['criterion'],
          'precision': 2,
          'unit': 'CNY分',
          'result': row['result'],
          'expected': expected['result'],
          'excessMinor': row['excessMinor'],
          'expectedExcessMinor': expected['excessMinor'],
          'difference': d,
          'excessDifference': x,
          'passed': equal,
          'evidence': equal
              ? 'match'
              : d == 0
              ? 'allocation'
              : x == 0
              ? 'amount'
              : 'both',
        };
      }
      body.addAll({
        'candidate': c['ref'],
        'seal': s['ref'],
        'actual': actual,
        'passed': passed,
        'design': {
          'AC-04': {
            'uniqueBy': m['uniqueBy'],
            'duplicate': m['duplicate'],
            'passed': unique,
          },
          'AC-05': {
            'sales': m['sales'],
            'adjustment': m['adjustment'],
            'passed': rights,
          },
        },
      });
    case MessageTask.summary:
      body.addAll({
        'review': prompt['review'],
        'scope': prompt['coverage'],
        'unverified': prompt['gaps'],
      });
  }
  return body;
}

String _stream(
  String text, {
  String reason = 'end_turn',
  bool usage = true,
  bool tail = true,
  String model = LiveProposalCodec.model,
}) {
  final events = [
    {
      'type': 'message_start',
      'message': {
        'id': 'm',
        'model': model,
        'role': 'assistant',
        'type': 'message',
        'content': [],
        'usage': {
          'input_tokens': 2,
          'cache_read_input_tokens': 0,
          'cache_creation_input_tokens': 0,
          'service_tier': 'standard',
        },
      },
    },
    {
      'type': 'content_block_start',
      'index': 0,
      'content_block': {'type': 'text', 'text': text},
    },
    {'type': 'content_block_stop', 'index': 0},
    {
      'type': 'message_delta',
      'delta': {'stop_reason': reason},
      if (usage) 'usage': {'output_tokens': 34},
    },
    if (tail) {'type': 'message_stop'},
  ];
  return events.map((e) => 'data: ${jsonEncode(e)}\n\n').join();
}

void main() {
  late _Authority auth;
  late OfflineLedger db;
  late MessageBudget budget;
  late Directory dir;
  late HttpServer server;
  late List<Json> prompts;
  late List<List<int>> received;
  late String Function(Json) respond;
  const project = 'private-project';
  const marker = 'INJECT_ME@example.invalid';
  final end = DateTime.utc(2027);
  RebatePosition view() => db.rebatePosition(project);
  void reopen() {
    db.close();
    auth.hook = null;
    auth.messageHook = null;
    db = OfflineLedger.open(dir, auth);
  }

  void twice(void Function() check) {
    for (var i = 0; i < 2; i++) {
      reopen();
      check();
    }
  }

  BudgetApproval decide(RebateDecision d) {
    final approval = db.proposeRebateDecision(project, d, reason: marker);
    auth.approved.add(approval.digest);
    expect(db.applyRebateDecision(approval), isTrue);
    expect(db.applyRebateDecision(approval), isFalse);
    return approval;
  }

  BudgetApproval fund(String batch, {DateTime? until}) {
    final a = db.proposeRebateBatch(
      project,
      batch: batch,
      limit: BigInt.from(100),
      perStep: BigInt.from(20),
      expires: until ?? end,
      reason: marker,
      trial: view().batch == RebateBatch.trial ? 'trial-1' : null,
    );
    auth.approved.add(a.digest);
    db.applyLimit(a);
    return a;
  }

  (OfflineMessage, BudgetPreview) prepare(String batch) {
    final msg = db.previewRebate(project);
    final q = db.previewQuote(
      basis: budget.basis,
      project: project,
      attempt: 'secret-attempt-${++budget.serial}',
      route: msg.route,
      executionRevision: 1,
      wire: msg.bytes,
      limits: (input: 20, output: msg.maxTokens, cache: 0),
      contextLimit: 8192,
      from: DateTime.utc(2026),
      until: end,
    );
    auth.prices.add(q.quoteId);
    final v = db.previewRebateSend(
      q,
      batch: batch,
      expires: auth.trustedUtc.add(const Duration(seconds: 15)),
    );
    return (msg, v);
  }

  void authorize(BudgetPreview v) {
    auth.grants.add(v.approval.digest);
    auth.approved.add(v.approval.digest);
  }

  Future<String> send(
    String batch, {
    void Function(Json)? change,
    String Function(Json)? raw,
    bool twice = false,
  }) async {
    final (m, v) = prepare(batch);
    expect(v.canReserve, isTrue, reason: view().audit);
    authorize(v);
    respond = (p) {
      final body = _answer(p);
      change?.call(body);
      return raw?.call(body) ?? _stream(jsonEncode(body));
    };
    final before = received.length;
    await Future.wait([db.sendMessage(v, m), if (twice) db.sendMessage(v, m)]);
    expect(received.length, before + 1);
    expect(received.last, m.bytes);
    final ticket = jsonDecode(v.approval.reviewText);
    final wire = utf8.decode(received.last);
    for (final banned in [
      marker,
      project,
      'secret-attempt',
      ticket['permit'],
      ticket['intent'],
      ticket['owner'],
      ticket['binding'],
      ticket['rebate']['author'],
      ticket['rebate']['baseline'],
      db.projects[project],
      db.bootId,
      'offline-placeholder',
      'perPayment',
      'correction',
      'metadata',
      'cache_control',
      'rebate_fixture',
    ]) {
      expect(wire, isNot(contains(banned)));
    }
    return ticket['intent'] as String;
  }

  void start() {
    decide(RebateDecision.sources);
    fund('trial');
  }

  Future<void> trial({DateTime? until}) async {
    start();
    final id = await send('trial');
    auth.plans.add(db.messagePosition(id).evidence!);
    reopen();
    decide(RebateDecision.plan);
    fund('base', until: until);
  }

  Future<void> blind() async {
    await trial();
    await send('base');
    decide(RebateDecision.progressive);
  }

  Future<void> sealed() async {
    await blind();
    await send('base');
  }

  Future<void> reject(int result, String batch) async {
    await send(batch, change: (b) => b['actual']['舍入']['result'] = result);
    await send(batch);
    expect(view().defects, ['AC-02:舍入']);
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('r7c-');
    auth = _Authority(await OfflineLoopback.bind());
    server = HttpServer.listenOn(auth.receiver.listener);
    prompts = [];
    received = [];
    server.listen((request) async {
      final bytes = await request.fold<List<int>>([], (a, b) => a..addAll(b));
      received.add(bytes);
      expect(request.method, 'POST');
      expect(request.uri.toString(), '/v1/messages?beta=true');
      expect(request.headers.host, '127.0.0.1');
      final body = jsonDecode(utf8.decode(bytes)) as Json;
      expect(body.keys, ['model', 'messages', 'max_tokens', 'stream']);
      expect(body['max_tokens'], 4096);
      final message = (body['messages'] as List).single as Json;
      expect(message.keys, ['role', 'content']);
      expect(message['role'], 'user');
      final prompt = jsonDecode(message['content'] as String) as Json;
      prompts.add(prompt);
      final r = request.response;
      r.headers
        ..set('request-id', 'request_${received.length}')
        ..contentType = ContentType('text', 'event-stream');
      r.add(utf8.encode(respond(prompt)));
      await r.close();
    });
    db = OfflineLedger.create(dir, auth, {project});
    budget = MessageBudget(auth, () => db)
      ..limit(200)
      ..limit(200, project: project);
  });
  tearDown(() async {
    db.close();
    await server.close(force: true);
    await auth.receiver.listener.close();
    dir.deleteSync(recursive: true);
  });

  for (final rounds in [0, 1, 2]) {
    for (final regen in [false, true]) {
      final count = 6 + rounds * 2 + (regen ? 1 : 0);
      test(
        'A3 B3 B5 B7 $count exact sends, sealed cases, estimated signature',
        () async {
          await blind();
          expect(received.length, 2);
          if (regen) {
            final id = await send('base', raw: (_) => _stream('```$marker```'));
            expect(view().regenerationOf, id);
            twice(() => expect(db.messagePosition(id).canRegenerate, isTrue));
            final g = fund('retry');
            expect(received.length, 3);
            expect(
              jsonDecode(g.reviewText)['regeneration']['failure'],
              db.messagePosition(id).evidence,
            );
            final child = await send('retry', twice: true);
            expect(received[2], received[3]);
            expect(child, isNot(id));
            expect(
              db.dispatchPosition(child).call,
              isNot(db.dispatchPosition(id).call),
            );
            expect(db.messagePosition(id).canRegenerate, isFalse);
          } else {
            await send('base');
          }
          final seal = jsonDecode(view().audit)['artifacts']['expectation'];
          expect(seal['body']['expected'].length, 6);
          final prompt = prompts.last;
          expect(
            prompt.keys,
            unorderedEquals([
              'role',
              'step',
              'refs',
              'decision',
              'samples',
              'criteria',
              'contract',
            ]),
          );
          expect(prompt['role'], 'QA');
          expect(prompt['criteria'].length, 3);
          expect(jsonEncode(prompt), isNot(contains('260000')));
          var batch = 'base';
          for (var i = 0; i < rounds; i++) {
            await reject(i + 2, batch);
            expect(view().failedRetests, i);
            expect(view().next, MessageTask.candidate);
            twice(() => expect(view().round, i));
            expect(prepare('base').$2.canReserve, isFalse);
            batch = 'fix-$i';
            fund(batch);
          }
          await send(batch);
          final candidate = prompts.last;
          expect(candidate.containsKey('seal'), isFalse);
          expect(candidate.containsKey('previous'), rounds > 0);
          expect(jsonEncode(candidate), isNot(contains(seal['digest'])));
          if (rounds == 0) {
            expect(jsonEncode(candidate), isNot(contains('260000')));
          }
          final (m, v) = prepare(batch);
          await expectLater(db.sendMessage(v, m), throwsStateError);
          expect(received.length, count - 2);
          await send(batch);
          expect(prompts.last['seal']['expected'], seal['body']['expected']);
          await send('base');
          expect(prompts.last.containsKey('candidate'), isFalse);
          expect(view().decision, RebateDecision.accept);
          expect(
            () => db.proposeRebateDecision(
              project,
              RebateDecision.accept,
              reason: ' ',
            ),
            throwsStateError,
          );
          final signed = decide(RebateDecision.accept);
          twice(() {
            final state = view();
            expect(state.next, isNull);
            expect(state.accepted, isTrue);
            expect(state.signature, signed.reviewText);
            final delivery = jsonDecode(state.signature)['delivery'];
            expect(delivery['D-02'], contains('未决'));
            expect(delivery['unverified'], contains('无发布授权'));
            expect(delivery['artifacts']['expectation'], seal);
            expect(
              delivery['artifacts']['candidate']['author'],
              isNot(seal['author']),
            );
            expect(delivery['artifacts']['review']['author'], seal['author']);
            expect(delivery['charges'].length, count);
            for (final item in delivery['charges']) {
              expect(
                [
                  item['kind'],
                  item['U0'],
                  item['U1'],
                  item['estimate'],
                  item['held'],
                  item['actual'],
                ],
                ['estimate', '20', '2', '2', '2', null],
              );
            }
            expect(db.pricing.held, BigInt.from(count * 2));
            expect(db.applyRebateDecision(signed), isFalse);
            expect((received.length, auth.leases), (count, count));
          });
        },
      );
    }
  }
  for (final (label, reason, usage, tail, model, terminal, known, eligible) in [
    ('end', 'end_turn', true, true, LiveProposalCodec.model, true, true, false),
    (
      'max',
      'max_tokens',
      true,
      true,
      LiveProposalCodec.model,
      true,
      true,
      true,
    ),
    (
      'missing usage',
      'max_tokens',
      false,
      true,
      LiveProposalCodec.model,
      true,
      false,
      false,
    ),
    (
      'missing tail',
      'max_tokens',
      true,
      false,
      LiveProposalCodec.model,
      false,
      false,
      false,
    ),
    (
      'refused',
      'refusal',
      true,
      true,
      LiveProposalCodec.model,
      true,
      true,
      false,
    ),
    ('alias', 'end_turn', true, true, 'alias', false, false, false),
  ]) {
    test(
      'D8 $label splits termination, accounting, delivery, regeneration',
      () async {
        await trial();
        final id = await send(
          'base',
          raw: (b) => _stream(
            jsonEncode(b),
            reason: reason,
            usage: usage,
            tail: tail,
            model: model,
          ),
        );
        twice(() {
          final p = db.dispatchPosition(id), m = db.messagePosition(id);
          expect(
            (p.terminal, p.held, p.postings, m.delivered, m.canRegenerate),
            (
              terminal,
              BigInt.from(known ? 2 : 20),
              1,
              label == 'end',
              eligible,
            ),
          );
          expect(view().regenerationOf, eligible ? id : null);
          expect(received.length, 2);
        });
        if (eligible) {
          expect(prepare('base').$2.canReserve, isFalse);
          fund('retry');
          expect(received.length, 2);
          await send(
            'retry',
            raw: (b) => _stream(jsonEncode(b), reason: 'max_tokens'),
          );
          twice(() {
            expect(view().next, isNull);
            expect(() => fund('again'), throwsStateError);
            expect(received.length, 3);
          });
        }
      },
    );
  }
  test('C7 B5 no default, profile import, forged legacy batch, stale boot or accidental auto-send', () async {
    expect(() => db.previewMessage(MessageTask.plan), throwsStateError);
    expect(() => db.previewRebate(project), throwsStateError);
    start();
    budget.limit(80, project: project, batch: 'autonomous');
    expect(() => prepare('autonomous'), throwsStateError);
    final (m, v) = prepare('trial');
    authorize(v);
    db.close();
    final legacy = MessageFixture(auth.receiver)..raw = auth.raw;
    expect(() => OfflineLedger.open(dir, legacy), throwsStateError);
    db = OfflineLedger.open(dir, auth);
    await expectLater(db.sendMessage(v, m), throwsStateError);
    expect((received.length, auth.leases), (0, 0));
    expect(dir.listSync().where((e) => e.path.contains('rebate-v1')), isEmpty);
  });
  test('B5 PM plan needs verified reopen, decision and base approval; D-01 is separate', () async {
    start();
    final id = await send('trial');
    expect(() => decide(RebateDecision.plan), throwsStateError);
    reopen();
    expect(() => decide(RebateDecision.plan), throwsStateError);
    auth.plans.add(db.messagePosition(id).evidence!);
    decide(RebateDecision.plan);
    expect(prepare('trial').$2.canReserve, isFalse);
    fund('base');
    expect(received.length, 1);
    await send('base');
    expect(() => db.previewRebate(project), throwsStateError);
    decide(RebateDecision.progressive);
    twice(() => expect(received.length, 2));
  });
  test('B3 PM truncation cannot regenerate', () async {
    start();
    final id = await send(
      'trial',
      raw: (b) => _stream(jsonEncode(b), reason: 'max_tokens'),
    );
    twice(() {
      expect(db.messagePosition(id).canRegenerate, isFalse);
      expect(() => fund('retry'), throwsStateError);
      expect(received.length, 1);
    });
  });
  for (final change in ['amount', 'allocation', 'derivation']) {
    test(
      'B7 wrong seal $change cannot be overwritten, even when candidate would agree',
      () async {
        await blind();
        final id = await send(
          'base',
          change: (b) {
            final row = b['expected']['上界'];
            switch (change) {
              case 'amount':
                row['result'] = 1;
              case 'allocation':
                row['excessMinor'] = 0;
              case 'derivation':
                row['derivation']['baseMinor'] = 1;
            }
          },
        );
        twice(() {
          expect(view().blocked, 'wrongSeal');
          expect(view().next, isNull);
          expect(db.messagePosition(id).canRegenerate, isFalse);
          expect(received.length, 3);
        });
      },
    );
  }
  for (final label in [
    'allocation',
    'sales',
    'duplicate',
    'falsePass',
    'falseComparison',
    'noQA',
  ]) {
    test('A3 B7 isolate $label, retain rejection at five sends', () async {
      await sealed();
      await send(
        'base',
        change: (b) {
          if (label == 'sales') {
            b['mapping']['sales'] = 'write';
          } else if (label == 'duplicate') {
            b['mapping']['duplicate'] = 'allow';
          } else {
            b['actual']['上界']['excessMinor'] = 0;
          }
        },
      );
      final id = await send(
        'base',
        change: (b) {
          if (label == 'falsePass') b['passed'] = true;
          if (label == 'falseComparison') {
            b['actual']['上界']['expectedExcessMinor'] = 0;
          }
          if (label == 'noQA') b['design'].remove('AC-05');
        },
      );
      twice(() {
        final m = db.messagePosition(id);
        expect(m.canRegenerate, label == 'noQA');
        expect(view().next, isNot(MessageTask.summary));
        expect(view().failedRetests, 0);
        expect(() => decide(RebateDecision.accept), throwsStateError);
        if (label.startsWith('false')) {
          expect(m.outcome, MessageOutcome.invalidEvidence);
        }
        if (m.delivered) {
          expect(view().defects, [
            switch (label) {
              'sales' => 'AC-05',
              'duplicate' => 'AC-04',
              _ => 'AC-01:上界',
            },
          ]);
        }
        expect(received.length, 5);
      });
    });
  }
  for (final label in ['noChange', 'failedRetests']) {
    test(
      'A3 durable $label, one reasoned exception only for failed retests',
      () async {
        await sealed();
        await reject(2, 'base');
        fund('fix1');
        await reject(label == 'noChange' ? 2 : 3, 'fix1');
        fund('fix2');
        if (label == 'noChange') {
          await send('fix2', change: (b) => b['actual']['舍入']['result'] = 2);
          twice(() {
            expect(view().blocked, 'noChange');
            expect(view().next, isNull);
            expect(view().unchanged, 2);
            expect(received.length, 8);
          });
        } else {
          await reject(4, 'fix2');
          twice(() {
            expect(view().blocked, 'failedRetests');
            expect(view().failedRetests, 2);
            expect(view().next, isNull);
            expect(() => fund('fix3'), throwsStateError);
          });
          expect(
            () => db.proposeRebateDecision(
              project,
              RebateDecision.extraRound,
              reason: '',
            ),
            throwsStateError,
          );
          decide(RebateDecision.extraRound);
          fund('fix3');
          await reject(5, 'fix3');
          twice(() {
            expect(view().blocked, 'lastRoundFailed');
            expect(view().failedRetests, 3);
            expect(() => decide(RebateDecision.extraRound), throwsStateError);
            expect(received.length, 11);
          });
        }
      },
    );
  }
  test(
    'B3 repeated missing evidence counted once per submission across restarts',
    () async {
      await blind();
      void omit(Json b) => b['expected']['舍入'].remove('derivation');
      await send('base', change: omit);
      reopen();
      fund('retry');
      await send('retry', change: omit);
      twice(() {
        expect(view().blocked, 'missingEvidence');
        expect(jsonDecode(view().audit)['missing'].values.single, 2);
        expect(received.length, 4);
      });
    },
  );
  for (final label in ['reference', 'summary', 'extra', 'duplicate', 'type']) {
    test('B3 $label malformed output gets one paid recovery', () async {
      await sealed();
      await send('base');
      if (label == 'summary') await send('base');
      final id = await send(
        'base',
        raw: (b) {
          switch (label) {
            case 'reference':
              b['candidate'] = 'wrong';
            case 'summary':
              b.remove('scope');
            case 'extra':
              b['path'] = marker;
            case 'duplicate':
              return _stream(
                '{"pa\\u0073sed":true,${jsonEncode(b).substring(1)}',
              );
            case 'type':
              b['actual']['上界']['result'] = 200000.0;
          }
          return _stream(jsonEncode(b));
        },
      );
      expect(db.messagePosition(id).canRegenerate, isTrue);
      fund('retry');
      await send('retry');
      if (label != 'summary') await send('base');
      expect(received.length, 7);
      expect(view().decision, RebateDecision.accept);
    });
  }
  for (final committed in [false, true]) {
    test(
      'B3 replay sealed delivery after commit=$committed is local and idempotent',
      () async {
        await blind();
        final (m, v) = prepare('base');
        authorize(v);
        final id = jsonDecode(v.approval.reviewText)['intent'] as String;
        auth.messageHook = (step, after) {
          if (step == MessageStep.delivery && after == committed) {
            throw StateError('exit');
          }
        };
        await expectLater(db.sendMessage(v, m), throwsStateError);
        reopen();
        expect(db.replayMessage(id), !committed);
        twice(() {
          expect(db.replayMessage(id), isFalse);
          expect(view().next, MessageTask.candidate);
          expect(received.length, 3);
          expect(db.dispatchPosition(id).postings, 1);
          expect(db.pricing.held, BigInt.from(6));
        });
      },
    );
  }
  test(
    'stale response posts once and never becomes deliverable after reset',
    () async {
      await blind();
      final id = await send('base', change: (_) => auth.dependencies = false);
      auth.dependencies = true;
      twice(() {
        expect(db.replayMessage(id), isFalse);
        expect(view().blocked, 'unverified');
        expect(db.pricing.held, BigInt.from(6));
        expect(received.length, 3);
      });
    },
  );
  test(
    'A3 expired base cannot fund summary, only a fresh summary approval works',
    () async {
      await trial(until: auth.trustedUtc.add(const Duration(minutes: 1)));
      await send('base');
      decide(RebateDecision.progressive);
      await send('base');
      await reject(2, 'base');
      fund('fix');
      await send('fix');
      await send('fix');
      auth.trustedUtc = auth.trustedUtc.add(const Duration(minutes: 2));
      expect(prepare('base').$2.canReserve, isFalse);
      final a = fund('summary');
      expect(jsonDecode(a.reviewText)['steps'], ['summary']);
      await send('summary');
      expect(received.length, 8);
    },
  );
  test(
    'A3 retest binds the actual revision package and current pair of aliases',
    () async {
      await sealed();
      await reject(2, 'base');
      final previous = prompts.last;
      fund('unused');
      fund('actual');
      await send('actual');
      expect(prepare('unused').$2.canReserve, isFalse);
      expect(received.length, 6);
      final id = await send(
        'actual',
        change: (body) => body['seal'] = previous['seal']['ref'],
      );
      expect(
        prompts.last['candidate']['ref'],
        isNot(previous['candidate']['ref']),
      );
      expect(prompts.last['seal']['ref'], isNot(previous['seal']['ref']));
      expect(db.messagePosition(id).canRegenerate, isTrue);
      expect(view().failedRetests, 0);
      fund('retry');
      await send('retry');
      await send('base');
      expect(view().decision, RebateDecision.accept);
      expect(received.length, 9);
    },
  );
  test(
    'B7 no signature on late revocation; historical evidence remains readable',
    () async {
      await sealed();
      await send('base');
      await send('base');
      await send('base');
      final approval = db.proposeRebateDecision(
        project,
        RebateDecision.accept,
        reason: 'seen',
      );
      auth.approved.add(approval.digest);
      auth.rebateEpoch++;
      expect(() => db.applyRebateDecision(approval), throwsStateError);
      twice(() {
        expect(view().accepted, isFalse);
        expect(view().next, isNull);
        expect(jsonDecode(view().audit)['artifacts'].length, 6);
        expect(received.length, 6);
      });
    },
  );
  test('B7 PM cannot turn design evidence into an integration claim', () async {
    await sealed();
    await send('base');
    await send('base');
    final id = await send(
      'base',
      change: (b) => b['unverified'].remove('permissions'),
    );
    expect(db.messagePosition(id).canRegenerate, isFalse);
    twice(() {
      expect(view().blocked, 'overclaim');
      expect(() => decide(RebateDecision.accept), throwsStateError);
    });
  });
  test(
    'A3 blocked rework cannot regenerate a valid rejection or leak QA values',
    () async {
      await sealed();
      await reject(2, 'base');
      final failed = prompts.last;
      expect(view().regenerationOf, isNull);
      expect(received.length, 5);
      fund('fix');
      await send('fix', raw: (_) => _stream('```$marker```'));
      final repair = prompts.last;
      expect(repair['previous']['actual']['舍入']['result'], 2);
      expect(
        repair['previous'].keys,
        unorderedEquals(['actual', 'changes', 'mapping', 'dependencies']),
      );
      expect(repair['revise'], ['AC-02:舍入']);
      expect(jsonEncode(repair), isNot(contains(failed['seal']['ref'])));
      expect(jsonEncode(repair), isNot(contains('expected')));
      fund('retry');
      await send('retry');
      expect(prompts.last, repair);
      await send('fix');
      await send('base');
      expect(view().decision, RebateDecision.accept);
      expect(received.length, 9);
    },
  );
  test('B7 historical signature immutable; changed artifact digest rejected by journal anchor', () async {
    await sealed();
    await send('base');
    await send('base');
    await send('base');
    decide(RebateDecision.accept);
    final file = '${dir.path}/project-${db.projects[project]}.db';
    db.close();
    final other = sqlite3.open(file);
    other.execute(
      "UPDATE request_event SET body=json_set(body,'\$.digest','replaced') WHERE kind='delivered'",
    );
    other.close();
    expect(() => OfflineLedger.open(dir, auth), throwsStateError);
    expect(received.length, 6);
  });
}
