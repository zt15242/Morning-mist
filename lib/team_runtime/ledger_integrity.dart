part of 'ledger_identity.dart';

const _rules = 'offline.projection.2';
const _projectionSchema = '''
 CREATE INDEX mirror_order ON entry(project,seq) WHERE project IS NOT NULL;
 CREATE TABLE ledger_view(shard INTEGER NOT NULL CHECK(shard BETWEEN 0 AND 1023),kind TEXT NOT NULL,id TEXT NOT NULL,body TEXT NOT NULL,
   PRIMARY KEY(shard,kind,id)) STRICT, WITHOUT ROWID;
 CREATE TABLE ledger_checkpoint(id INTEGER PRIMARY KEY CHECK(id=1),body TEXT NOT NULL) STRICT;
 CREATE TABLE ledger_snapshot(id INTEGER PRIMARY KEY CHECK(id=1),body TEXT NOT NULL) STRICT;
''';

// Same SHA-256 on every host. The Darwin system implementation avoids a Dart
// byte loop over the entire journal on every cold open. No key material.
@Native<Pointer<Uint8> Function(Pointer<Uint8>, Uint32, Pointer<Uint8>)>(
  symbol: 'CC_SHA256',
  isLeaf: true,
)
external Pointer<Uint8> _sha(
  Pointer<Uint8> bytes,
  int length,
  Pointer<Uint8> out,
);
final _nativeHash =
    Platform.isMacOS && DynamicLibrary.process().providesSymbol('CC_SHA256');
String _blockHash(Uint8List bytes) {
  if (!_nativeHash || bytes.isEmpty) {
    return base64.encode(sha256.convert(bytes).bytes);
  }
  final result = Uint8List(32);
  _sha(bytes.address, bytes.length, result.address);
  return base64.encode(result);
}

// A prefix ends at a block boundary; an incomplete block is always re-read.
// Never restore this cache from SQLite. It lives only under a single verified
// connection generation and is discarded on rollback or loss of continuity.
final class _JournalRoot {
  int covered = 0;
  String prefix = '';
}

// A full desktop scan also supplies the expected project bytes. Keep only
// hashes until the external checkpoint is confirmed, never data from a prior
// open. Each project is compared in sequence, including gaps and trailing rows.
final class _MirrorScan {
  final blocks = <String, List<({int count, int last, String hash})>>{};
  // Highly interleaved journals are cheaper to walk by the existing project
  // index. Bound temporary hashes and avoid thousands of tiny range queries.
  bool fallback = false;
  int _parts = 0;

  void add(String project, int count, int last, String hash) {
    if (fallback) return;
    if (++_parts > 8192) {
      blocks.clear();
      fallback = true;
      return;
    }
    (blocks[project] ??= []).add((count: count, last: last, hash: hash));
  }
}

String _frame(String column) =>
    "coalesce(length(CAST($column AS BLOB))||':'||$column,'-')";
String _frames(List<String> cols) => cols.map(_frame).join('||');

extension LedgerIntegrity on OfflineLedger {
  void _changed(String kind) {
    _verifiedBook = null;
    _verifiedPricing = null;
    if (kind == 'budgetTicket') _verifiedTickets = null;
  }

  void _resetVerification() {
    _changed('budgetTicket');
    _roots.clear();
    _viewBlocks.clear();
  }

  void _beginVerification() {
    _resetVerification();
    _verifiedVersions = _versions();
  }

  void _checkVersions() {
    final old = _verifiedVersions;
    final current = _versions();
    _require(
      old != null &&
          old.length == current.length &&
          current.indexed.every((e) => e.$2 == old[e.$1]),
      'Unknown ledger write; reopen for verification',
    );
  }

  List<Object> _journal(
    Database db,
    List<List<Object?>> extra, {
    _MirrorScan? mirrors,
  }) {
    final desktop = db == _db;
    final table = desktop ? 'entry' : 'request_event';
    final cols = ['seq', 'kind', 'id', 'body', if (desktop) 'project'];
    final root = _roots.putIfAbsent(db, _JournalRoot.new);
    var count = root.covered;
    var previous = root.prefix;
    const block = 512;
    final records =
        'SELECT ${cols.join(',')} FROM $table WHERE seq>? AND seq<=?';
    final more = List.filled(
      extra.length,
      ' UNION ALL SELECT ${List.filled(cols.length, '?').join(',')}',
    ).join();
    final last = _next(db, table) - 1 + extra.length;
    _require(last >= count, 'Journal rolled back');
    _require(
      mirrors == null || (desktop && count == 0 && extra.isEmpty),
      'Incomplete mirror scan',
    );
    final query = db.prepare('''
      SELECT count(*) AS n, CAST(group_concat(${_frames(cols)},'') AS BLOB) AS bytes
      ${mirrors == null ? '' : ', count(project) AS assigned, min(project) AS lo, max(project) AS hi'}
      FROM (SELECT * FROM ($records$more) WHERE seq>? AND seq<=? ORDER BY seq)
    ''');
    try {
      while (count < last) {
        _checkStop();
        final end = min(count + block, last);
        final row = query.select([
          count,
          end,
          for (final r in extra) ...r,
          count,
          end,
        ]).single;
        _require(row['n'] == end - count, 'Missing ledger entry');
        final hash = _blockHash(row['bytes'] as Uint8List);
        previous = _digest([previous, end, hash]);
        if (mirrors != null && !mirrors.fallback && row['assigned'] != 0) {
          if (row['assigned'] == row['n'] && row['lo'] == row['hi']) {
            mirrors.add(row['lo'] as String, end - count, end, hash);
          } else {
            // At a project boundary only reframe this mixed block. A NULL
            // project belongs to the desktop alone, never to any mirror.
            final parts = db.select(
              '''
              SELECT project, count(*) AS n,
                CAST(group_concat(${_frames(cols)}, '' ORDER BY seq) AS BLOB) AS bytes
              FROM entry NOT INDEXED WHERE seq>? AND seq<=? AND project IS NOT NULL
              GROUP BY project
            ''',
              [count, end],
            );
            var assigned = 0;
            for (final part in parts) {
              final n = part['n'] as int;
              assigned += n;
              mirrors.add(
                part['project'] as String,
                n,
                end,
                _blockHash(part['bytes'] as Uint8List),
              );
            }
            _require(
              assigned == row['assigned'],
              'Incomplete project coverage',
            );
          }
        }
        count = end;
        if (extra.isEmpty && count % block == 0) {
          root
            ..covered = count
            ..prefix = previous;
        }
      }
    } finally {
      query.close();
    }
    _require(
      db.select('SELECT 1 FROM $table WHERE seq<=0 LIMIT 1').isEmpty,
      'Invalid sequence',
    );
    return [count, previous];
  }

  String _source({
    _MirrorScan? mirrors,
    List<Object?>? confirmation,
    String? projectId,
    List<List<Object?>> extra = const [],
  }) => jsonEncode([
    _rules,
    _billingIdentity,
    _journal(_db, [?confirmation], mirrors: mirrors),
    if (_dispatchEnabled)
      for (final project in projects.keys)
        [
          project,
          _journal(
            _projectDb(project),
            project == projectId ? extra : const [],
          ),
        ],
  ]);

  void _verifyMirror(String project, {int? before}) {
    final db = _connections[_projectFile(project)]!;
    final cols = _frames(['seq', 'kind', 'id', 'body', 'project']);
    var cursor = 0;
    while (true) {
      _checkStop();
      Row read(Database source, bool mirror) => source
          .select(
            '''
        SELECT max(seq) AS last,CAST(group_concat($cols,'') AS BLOB) AS bytes FROM
        (SELECT * FROM entry WHERE seq>? ${mirror ? '' : 'AND project=?'}
        ${before == null || mirror ? '' : 'AND seq<?'} ORDER BY seq LIMIT 512)
      ''',
            [cursor, if (!mirror) project, if (!mirror) ?before],
          )
          .single;
      final expected = read(_db, false), actual = read(db, true);
      _require(
        expected['last'] == actual['last'] &&
            (expected['last'] == null ||
                _blockHash(expected['bytes'] as Uint8List) ==
                    _blockHash(actual['bytes'] as Uint8List)),
        'Project history mismatch',
      );
      if (expected['last'] == null) break;
      cursor = expected['last'] as int;
    }
    _require(
      db.select('SELECT 1 FROM entry WHERE seq<=0 LIMIT 1').isEmpty,
      'Invalid mirror sequence',
    );
  }

  void _checkMirrorScan(_MirrorScan scan) {
    final fields = _frames(['seq', 'kind', 'id', 'body', 'project']);
    for (final project in projects.keys) {
      _checkStop();
      final db = _projectDb(project);
      var cursor = 0;
      final query = db.prepare('''
        SELECT count(*) AS n, CAST(group_concat($fields,'') AS BLOB) AS bytes
        FROM (SELECT * FROM entry WHERE seq>? AND seq<=? ORDER BY seq LIMIT 513)
      ''');
      try {
        for (final block in scan.blocks.remove(project) ?? const []) {
          _checkStop();
          final row = query.select([cursor, block.last]).single;
          _require(
            row['n'] == block.count &&
                _blockHash(row['bytes'] as Uint8List) == block.hash,
            'Project history mismatch',
          );
          cursor = block.last;
        }
      } finally {
        query.close();
      }
      _require(
        db.select('SELECT 1 FROM entry WHERE seq<=0 OR seq>? LIMIT 1', [
          cursor,
        ]).isEmpty,
        'Unexpected project history',
      );
    }
    _require(scan.blocks.isEmpty, 'Unregistered project history');
  }

  String _checkpoint({
    _MirrorScan? mirrors,
    List<Object?>? confirmation,
    String? projectId,
    List<List<Object?>> extra = const [],
  }) {
    final source = _source(
      mirrors: mirrors,
      confirmation: confirmation,
      projectId: projectId,
      extra: extra,
    );
    final local = _db.select('SELECT body FROM ledger_checkpoint WHERE id=1');
    _require(local.length == 1, 'Missing ledger checkpoint');
    return jsonEncode([
      _digest(source),
      _digest(local.single['body'] as String),
    ]);
  }

  // Stable, non-security partition function. The SHA-256 of every ordered
  // framed row (including its key) is what authenticates each partition.
  int _shard(String kind, String id) {
    var n = 0;
    for (final c in '$kind:$id'.codeUnits) {
      n = (n * 31 + c) & 1023;
    }
    return n;
  }

  List<Object> _viewRoot({Set<int>? changed}) {
    final fields = _frames(['kind', 'id', 'body']);
    final statement = _db.prepare(
      "SELECT count(*) AS n, CAST(group_concat($fields,'') AS BLOB) AS bytes FROM (SELECT kind,id,body FROM ledger_view WHERE shard=? ORDER BY kind,id)",
    );
    try {
      final full = changed == null || _viewBlocks.length != 1024;
      for (final shard in full ? Iterable.generate(1024) : changed) {
        _checkStop();
        final row = statement.select([shard]).single;
        _viewBlocks[shard] = (
          row['n'] as int,
          row['bytes'] == null ? '' : _blockHash(row['bytes'] as Uint8List),
        );
      }
    } finally {
      statement.close();
    }
    final count = _viewBlocks.values.fold<int>(0, (a, b) => a + b.$1);
    if (changed == null) {
      _require(
        _db.select('SELECT count(*) FROM ledger_view').single.values.first ==
            count,
        'Unknown projection keys',
      );
    }
    return [
      count,
      _digest([
        for (var i = 0; i < 1024; i++) [_viewBlocks[i]!.$1, _viewBlocks[i]!.$2],
      ]),
    ];
  }

  bool _addReservation(_Json t) {
    final book = _verifiedBook;
    if (book == null ||
        book.month != t['month'] ||
        book.statements.isNotEmpty ||
        _viewBlocks.length != 1024) {
      return false;
    }
    final id = t['quoteId'] as String;
    final intent = t['intent'] as String;
    final quote = TeamQuote._(t['quote'] as _Json);
    final p = ChargePosition._(quote);
    _require(
      !book.tickets.containsKey(intent) &&
          !book.pricing._positions.containsKey(id) &&
          book.pricing._allows(quote._data['basis'] as _Json),
      'Duplicate or frozen reservation',
    );
    book.tickets[intent] = t;
    book.pricing._positions[id] = p;
    book.pricing._currencies.add(quote._data['basis']['currency']);
    book.record(t);
    final dirty = <int>{};
    void put(String kind, String key, Object value) {
      final shard = _shard(kind, key);
      dirty.add(shard);
      _db.execute('INSERT OR REPLACE INTO ledger_view VALUES(?,?,?,?)', [
        shard,
        kind,
        key,
        jsonEncode(value),
      ]);
    }

    put('balance', id, _chargeState(p));
    put('single', intent, [t['cap'], p.held.toString()]);
    for (final key in book.keys(quote.project, t['batch'] as String)) {
      put('budget', key, [
        book.limit(key).toString(),
        book.totals[key].toString(),
      ]);
    }
    final body = jsonEncode([
      _rules,
      _billingIdentity,
      _viewRoot(changed: dirty),
    ]);
    _db.execute('UPDATE ledger_checkpoint SET body=? WHERE id=1', [body]);
    return true;
  }

  String get _projectionMonth {
    final row = _db.select(
      "SELECT body FROM entry WHERE kind IN ('budgetLimit','budgetTicket','budgetClose') ORDER BY seq DESC LIMIT 1",
    );
    if (row.isEmpty) return '1970-01';
    final body = jsonDecode(row.single['body'] as String) as _Json;
    if (body['kind'] == null) {
      final start = DateTime.parse('${body['month']}-01T00:00:00Z');
      return _month(DateTime.utc(start.year, start.month + 1));
    }
    return body['month'] as String;
  }

  void _projectRows(
    void Function(String, String, Object) add, {
    bool review = false,
  }) {
    final pricing = _pricing();
    final month = _projectionMonth;
    final book = _budgeted ? _book(month) : null;
    for (final entry in pricing._positions.entries) {
      final p = entry.value;
      add('balance', entry.key, _chargeState(p));
      if (p.frozen) {
        add('freeze', entry.key, [
          p._invalidInitial,
          p._invalidProof,
          p._conflict,
          p._reviewHold?.toString(),
        ]);
      }
    }
    if (review) _reviewBoundary(ReviewStep.projecting);
    if (book != null) {
      for (final e in book.totals.entries) {
        add('budget', e.key, [
          book.limit(e.key).toString(),
          e.value.toString(),
        ]);
      }
      for (final t in book.tickets.values) {
        add('single', t['intent'] as String, [
          t['cap'],
          book.position(t).held.toString(),
        ]);
      }
    }
    for (final kind in [
      'dispute',
      'review',
      'quarantine',
      'reviewSync',
      'pricingLoss',
      'statementBreach',
    ]) {
      for (final e in _records(kind).entries) {
        add(kind, e.key, _digest(e.value));
      }
    }
    for (final e in pricing._positions.entries) {
      final p = e.value;
      if (p._events > 0) {
        add('event', e.key, [p._events, p._lastEvent, p._call]);
      }
    }
  }

  List<Object?> _chargeState(ChargePosition p) => [
    p.held.toString(),
    p._call,
    p.terminal,
    p.estimate?.toString(),
    p.u1?.toString(),
    p.actual?.toString(),
    p._proof,
    p._higher.toString(),
    p._unsent,
    p._invalidInitial,
    p._invalidProof,
    p._conflict,
    p._reviewHold?.toString(),
  ];

  void _installProjection({bool review = false, bool repair = false}) {
    _db.execute('DELETE FROM ledger_view');
    final insert = _db.prepare('INSERT INTO ledger_view VALUES(?,?,?,?)');
    try {
      _projectRows(
        (kind, id, body) =>
            insert.execute([_shard(kind, id), kind, id, jsonEncode(body)]),
        review: review,
      );
    } finally {
      insert.close();
    }
    final body = jsonEncode([_rules, _billingIdentity, _viewRoot()]);
    if (repair) {
      _require(
        _db.select('SELECT body FROM ledger_checkpoint').single['body'] == body,
        'Reconstruction does not match trusted checkpoint',
      );
    } else {
      _db.execute('INSERT OR REPLACE INTO ledger_checkpoint VALUES(1,?)', [
        body,
      ]);
    }
    if (review) _reviewBoundary(ReviewStep.installed);
  }

  List<Object> _verifyHistory({required bool repair, bool useSnapshot = true}) {
    // A staged recovery may have already verified a prefix; retain the full
    // independent mirror walk in that case instead of trusting a partial scan.
    final mirrors = (_roots[_db]?.covered ?? 0) == 0 ? _MirrorScan() : null;
    _require(
      _checkpoint(mirrors: mirrors) == _state['checkpoint'],
      'Ledger checkpoint mismatch',
    );
    if (mirrors != null && !mirrors.fallback) {
      _checkMirrorScan(mirrors);
    } else {
      for (final project in projects.keys) {
        _verifyMirror(project);
      }
    }
    if (!repair) {
      if (useSnapshot) _loadSnapshot();
      _pricing();
      if (_budgeted) _book(_projectionMonth);
    }
    final checkpoint = _db
        .select('SELECT body FROM ledger_checkpoint')
        .single['body'];
    if (repair) {
      _db.execute('BEGIN IMMEDIATE');
      try {
        _installProjection(repair: true);
        _checkVersions();
        _require(_registry.read() == _raw, 'Lost repair ownership');
        _db.execute('COMMIT');
      } finally {
        if (!_db.autocommit) _db.execute('ROLLBACK');
      }
    }
    final tables = _viewRoot();
    _require(
      checkpoint == jsonEncode([_rules, _billingIdentity, tables]),
      'Damaged projection; explicit repair required',
    );
    _checkVersions();
    return tables;
  }
}
