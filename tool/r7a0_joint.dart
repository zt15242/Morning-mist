// R7a-0 round 4. From workspace root: dart run tool/r7a0_joint.dart
// A single synthetic call per database. No provider, native secrets or project DB.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:bao_agent/bao_agent.dart';
import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

import 'r7a0_isolation.dart' show Fixture, LocalFactory;
import 'r7a0_quote.dart' as q;

void check(bool ok, String label) {
  if (!ok) throw StateError(label);
}

const body = {
  'model': 'exact-test-model-v1',
  'messages': [
    {'role': 'user', 'content': 'local'},
  ],
  'max_tokens': 4,
  'stream': true,
};
String digest(Object value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();
final random = Random.secure();
String id() => base64Url.encode(List.generate(24, (_) => random.nextInt(256)));

typedef Ticket = ({String store, String boot, int seq, String wire});

// Dedicated WAL file, never used for business data. A separate SQLite connection
// competes for BEGIN IMMEDIATE; the owner transaction lasts for the host lifetime.
Database acquire(String root) {
  final db = sqlite3.open('$root/owner.db', mode: OpenMode.readWrite);
  try {
    db.execute('PRAGMA busy_timeout=0');
    db.execute('BEGIN IMMEDIATE');
    return db;
  } catch (_) {
    db.close();
    rethrow;
  }
}

String createStore(String base, String name) {
  final root = Directory('$base/$name')..createSync();
  final owner = sqlite3.open('${root.path}/owner.db');
  check(
    owner.select('PRAGMA journal_mode=WAL').single.values.first == 'wal',
    'owner WAL',
  );
  owner.execute('CREATE TABLE owner(marker INTEGER)');
  owner.close();
  final db = sqlite3.open('${root.path}/ledger.db');
  db.execute('PRAGMA journal_mode=WAL');
  db.execute('''CREATE TABLE call(store TEXT, boot TEXT, seq INTEGER, wire TEXT,
    state TEXT, held INTEGER, frozen INTEGER, version INTEGER, cap INTEGER)''');
  db.execute("INSERT INTO call VALUES (?, '', 0, '', 'idle', 0, 0, 0, 59)", [
    id(),
  ]);
  db.close();
  return root.path;
}

class Host {
  final Database lock;
  late final Database db;
  final boot = id();
  Host(String root) : lock = acquire(root) {
    db = sqlite3.open('$root/ledger.db', mode: OpenMode.readWrite);
    db.execute('PRAGMA synchronous=FULL');
    db.execute(
      """UPDATE call SET boot=?, state=CASE state WHEN 'ready' THEN 'idle'
      WHEN 'starting' THEN 'unknown' ELSE state END,
      held=CASE WHEN state='ready' THEN 0 ELSE held END""",
      [boot],
    );
  }
  Row get row => db.select('SELECT * FROM call').single;
  void close() {
    db.close();
    lock.close();
  }

  Ticket? reserve({bool approved = true}) {
    if (!approved) return null;
    final cost = q.reserve(q.terms, q.binding)!;
    final wire = digest(body);
    final rows = db.select(
      """UPDATE call SET state='ready',seq=seq+1,wire=?,held=?
      WHERE boot=? AND state='idle' AND frozen=0 AND cap>=? RETURNING store,seq""",
      [wire, cost, boot, cost],
    );
    if (rows.isEmpty) return null;
    return (
      store: rows.single['store'] as String,
      boot: boot,
      seq: rows.single['seq'] as int,
      wire: wire,
    );
  }

  bool matches(Ticket t, String state) {
    final r = row;
    return r['store'] == t.store &&
        boot == t.boot &&
        r['boot'] == boot &&
        r['seq'] == t.seq &&
        r['wire'] == t.wire &&
        t.wire == digest(body) &&
        r['state'] == state &&
        r['frozen'] == 0 &&
        r['held'] == q.reserve(q.terms, q.binding) &&
        (r['held'] as int) <= (r['cap'] as int);
  }

  void transition(Ticket t, String from, String to) {
    db.execute(
      '''UPDATE call SET state=?,held=CASE WHEN ?='unsent' THEN 0 ELSE held END
      WHERE store=? AND boot=? AND seq=? AND wire=? AND state=?''',
      [to, to, t.store, t.boot, t.seq, t.wire, from],
    );
    check(db.updatedRows == 1, 'stale transition');
  }

  void receipt(
    int version,
    Map<String, Object> evidence, {
    bool interrupt = false,
  }) {
    if (evidence['call'] != q.proof['call'] ||
        evidence['quote'] != q.terms['source']) {
      return;
    }
    db.execute('BEGIN IMMEDIATE');
    try {
      final r = row;
      if (version > (r['version'] as int) &&
          ['unknown', 'settled'].contains(r['state'])) {
        final result = q.settle(q.reserve(q.terms, q.binding)!, evidence);
        final frozen = r['frozen'] == 1 || result.decision == q.Decision.freeze;
        final held = frozen ? max(r['held'] as int, result.held) : result.held;
        db.execute('UPDATE call SET held=?', [held]);
        if (interrupt) throw StateError('injected rollback');
        db.execute("UPDATE call SET frozen=?, version=?, state=?", [
          frozen ? 1 : 0,
          version,
          result.decision == q.Decision.tighten ? 'settled' : r['state'],
        ]);
      }
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }
}

// Test-only seam after actual postUrl readiness, before streamOnce sets headers.
class Prepared implements HttpClient {
  final HttpClient inner;
  final Future<void> Function() ready;
  Prepared(this.inner, this.ready);
  @override
  set connectionTimeout(Duration? value) => inner.connectionTimeout = value;
  @override
  set idleTimeout(Duration value) => inner.idleTimeout = value;
  @override
  void close({bool force = false}) => inner.close(force: force);
  @override
  Future<HttpClientRequest> postUrl(Uri url) async {
    final request = await inner.postUrl(url);
    request.done.ignore();
    try {
      await ready();
      return request;
    } catch (_) {
      request.abort();
      rethrow;
    }
  }

  @override
  dynamic noSuchMethod(Invocation i) =>
      throw UnsupportedError(i.memberName.toString());
}

Future<void> attempt(
  Host host,
  LocalFactory local,
  Ticket? t,
  String fault,
) async {
  if (t == null || !host.matches(t, 'ready')) return;
  final store = Fixture();
  final lease = store.issue();
  late String observation;
  var started = false;
  final client = AnthropicClient(
    ApiConfig(
      baseUrl: 'http://127.0.0.1:${local.port}',
      apiKey: lease.value,
      maxRetries: 0,
    ),
    httpClient: () => Prepared(local.open(), () async {
      if (fault == 'changed') store.value = 'synthetic-b';
      observation = await Future<String>(() => store.value);
      if (observation != lease.value || !host.matches(t, 'ready')) return;
      host.transition(t, 'ready', 'starting');
      started = true;
      if (fault == 'before') exit(71);
      if (fault == 'rotate') {
        await store.replace('synthetic-b', Future.value());
        await store.replace('synthetic-a', Future.value());
      }
      if (fault == 'expire') store.now = lease.until;
      if (fault == 'revoke') store.invalidate();
      if (fault == 'budget') host.db.execute('UPDATE call SET cap=58');
    }),
  );
  await client
      .streamOnce(
        const ModelRequest(body),
        cancel: CancelToken(),
        commit: (send) {
          if (!started) {
            host.transition(t, 'ready', 'unsent');
            return;
          }
          final sent =
              host.matches(t, 'starting') &&
              store.commit(lease, observation, send);
          host.transition(t, 'starting', sent ? 'unknown' : 'unsent');
        },
      )
      .drain<void>()
      .timeout(const Duration(seconds: 12));
}

Future<void> lockTest(String root) async {
  final owner = acquire(root);
  try {
    final other = acquire(root);
    other.close();
    throw StateError('second owner');
  } on SqliteException catch (e) {
    check(e.resultCode == 5, 'not SQLITE_BUSY');
  }
  // Close an additional ordinary handle to the same file (original counterexample).
  File('$root/owner.db').openSync().closeSync();
  Future<int> contender() async {
    final result = await Process.run('python3', [
      '-I',
      '-c',
      '''
import sqlite3,sys
c=sqlite3.connect(sys.argv[1], timeout=0)
try: c.execute('BEGIN IMMEDIATE')
except sqlite3.OperationalError as e:
    if e.sqlite_errorcode!=sqlite3.SQLITE_BUSY: raise
    sys.exit(23)
''',
      '$root/owner.db',
    ]);
    return result.exitCode;
  }

  check(
    await contender() == 23,
    'other process acquired after secondary close',
  );
  owner.close();
  check(await contender() == 0, 'release failed');
  stdout.writeln(
    'WAL owner: second connection and separate process blocked after handle close; release verified',
  );
}

Future<void> main(List<String> args) async {
  if (args.isNotEmpty) {
    final root = Directory(args.first).resolveSymbolicLinksSync();
    final parent = Directory.systemTemp.resolveSymbolicLinksSync();
    check(
      RegExp(
        '^${RegExp.escape(parent)}/r7a0-joint-[a-zA-Z0-9_-]+/(before|after)\$',
      ).hasMatch(root),
      'scratch only',
    );
    final port = int.parse(args[1]);
    check(
      port > 1024 &&
          port < 65536 &&
          File('$root/nonce').readAsStringSync() == args[2],
      'scratch binding',
    );
    final h = Host(root);
    await attempt(
      h,
      LocalFactory(port),
      h.reserve(),
      Directory(root).uri.pathSegments.reversed.elementAt(1),
    );
    throw StateError('child should have stopped');
  }
  final temp = Directory.systemTemp.createTempSync('r7a0-joint-');
  final base = temp.resolveSymbolicLinksSync();
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final local = LocalFactory(server.port);
  var posts = 0;
  final received = Completer<void>();
  final release = Completer<void>();
  server.listen((r) async {
    final bytes = await r.fold<List<int>>([], (a, b) => a..addAll(b));
    check(
      r.method == 'POST' &&
          r.uri.toString() == '/v1/messages' &&
          r.headers.value('x-api-key') == 'synthetic-a' &&
          sha256.convert(bytes).toString() == digest(body),
      'wire',
    );
    if (++posts == 2) {
      received.complete();
      await release.future;
      return;
    }
    r.response.headers.contentType = ContentType('text', 'event-stream');
    r.response.write('event: message_stop\ndata: {"type":"message_stop"}\n\n');
    await r.response.close();
  });
  try {
    await lockTest(createStore(base, 'lock'));
    final a = Host(createStore(base, 'a'));
    final bPath = createStore(base, 'b');
    final b = Host(bPath);
    final old = a.reserve()!;
    final current = b.reserve()!;
    check(old.seq == current.seq, 'same sequence control');
    for (final wrong in [
      old,
      (
        store: old.store,
        boot: current.boot,
        seq: current.seq,
        wire: current.wire,
      ),
      (
        store: current.store,
        boot: old.boot,
        seq: current.seq,
        wire: current.wire,
      ),
      (
        store: current.store,
        boot: current.boot,
        seq: current.seq,
        wire: digest('different'),
      ),
    ]) {
      await attempt(b, local, wrong, 'none');
    }
    check(b.matches(current, 'ready'), 'wrong ticket disturbed valid one');
    a.close();
    b.close();
    final reopened = Host(bPath);
    await attempt(reopened, local, current, 'none');
    await attempt(reopened, local, reopened.reserve(approved: false), 'none');
    check(local.connections == 0 && posts == 0, 'invalid preparation');
    reopened.close();
    for (final fault in ['changed', 'rotate', 'expire', 'revoke', 'budget']) {
      final h = Host(createStore(base, fault));
      await attempt(h, local, h.reserve(), fault);
      check(
        h.row['state'] == 'unsent' && h.row['held'] == 0 && posts == 0,
        fault,
      );
      h.close();
    }
    final good = Host(createStore(base, 'good'));
    final t = good.reserve()!;
    await attempt(good, local, t, 'none');
    await attempt(good, local, t, 'none');
    check(
      local.connections == 6 && posts == 1 && good.row['held'] == 59,
      'send once',
    );
    good.close();
    stdout.writeln(
      'Preflight: 6 rejected, zero connections. Ready: 5 denied, 1 exact POST, replay denied',
    );
    for (final point in ['before', 'after']) {
      final root = createStore(base, point);
      final nonce = id();
      File('$root/nonce').writeAsStringSync(nonce);
      final proc = await Process.start('dart', [
        'run',
        Platform.script.toFilePath(),
        root,
        '${server.port}',
        nonce,
      ]);
      final errors = proc.stderr.transform(utf8.decoder).join();
      unawaited(proc.stdout.drain<void>());
      try {
        if (point == 'after') {
          await Future.any([
            received.future,
            proc.exitCode.then((_) async {
              throw StateError(await errors);
            }),
          ]).timeout(const Duration(seconds: 35));
          check(proc.kill(ProcessSignal.sigkill), 'stop sender');
        }
        final code = await proc.exitCode.timeout(const Duration(seconds: 35));
        check(
          code == (point == 'before' ? 71 : -9),
          'unexpected exit $code ${await errors}',
        );
      } finally {
        proc.kill();
        await proc.exitCode;
      }
      for (var i = 0; i < 2; i++) {
        final restart = Host(root);
        check(
          restart.row['state'] == 'unknown' &&
              restart.row['held'] == 59 &&
              restart.reserve() == null,
          'recovery',
        );
        restart.close();
      }
      check(posts == (point == 'before' ? 1 : 2), 'unexpected retry');
      if (point == 'before') continue;
      final ledger = Host(root);
      ledger.receipt(1, q.proof);
      check(ledger.row['held'] == 12, 'settle');
      final higher = {
        ...q.proof,
        'input': 11,
        'output': 4,
        'cache': 2,
        'tier': 2,
      };
      try {
        ledger.receipt(2, higher, interrupt: true);
        throw StateError('missing rollback');
      } on StateError catch (e) {
        check(e.message == 'injected rollback', 'rollback');
      }
      check(
        ledger.row['held'] == 12 &&
            ledger.row['frozen'] == 0 &&
            ledger.row['version'] == 1,
        'partial change',
      );
      ledger.receipt(2, higher);
      ledger.close();
      final finalHost = Host(root);
      finalHost.receipt(2, higher);
      finalHost.receipt(1, q.proof);
      check(
        finalHost.row['held'] == 62 &&
            finalHost.row['frozen'] == 1 &&
            finalHost.row['version'] == 2 &&
            finalHost.reserve() == null,
        'frozen replay',
      );
      finalHost.close();
    }
    stdout.writeln(
      'Before/after interruption: 0/1 POST, unknown held 59 across two restarts each; no retry. Injected receipts: 59 -> 12 -> rollback -> 62 frozen, duplicate/stale ignored',
    );
  } finally {
    release.complete();
    await server.close(force: true);
    temp.deleteSync(recursive: true);
  }
  check(!temp.existsSync(), 'cleanup');
}
