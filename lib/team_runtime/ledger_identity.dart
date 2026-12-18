import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';
import 'dart:math';

import 'package:bao_agent/bao_agent.dart'
    show
        AnthropicClient,
        ApiConfig,
        CancelToken,
        Cancelled,
        ModelRequest,
        ApiError;
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

part 'ledger_review.dart';
part 'ledger_pricing.dart';
part 'ledger_budget.dart';
part 'ledger_dispatch.dart';
part 'ledger_messages.dart';
part 'ledger_response.dart';
part 'ledger_rebate.dart';
part 'ledger_rebate_codec.dart';
part 'ledger_integrity.dart';
part 'ledger_snapshot.dart';

/// One protected slot per desktop, independent of the workspace and its backups.
/// Implementations must distinguish unavailable/lost storage from first use,
/// durably compare-and-swap the exact value, and attest physical file identity.
/// Only the isolated test host supplies an implementation in this phase.
abstract interface class OfflineLedgerRegistry {
  String? read();
  void replace(String? expected, String next);
  String fileIdentity(File file);

  /// Independent confirmation of retirement and reconciliation of this source.
  bool permitsMigration(String sourceRegistration, String destination);

  /// Independent proof of final reconciliation, never inferred from local rows.
  bool confirmsSync(String preparation, String proof);

  /// Lookup of an authenticated, currently authorized approval of the exact text.
  ReviewAuthority? approvalFor(String digest);
}

typedef _Json = Map<String, dynamic>;

String _digest(Object value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();

String _id() {
  final random = Random.secure();
  return base64Url.encode(List.generate(24, (_) => random.nextInt(256)));
}

void _require(bool condition, String reason) {
  if (!condition) throw StateError(reason);
}

const _mode = 'team.offline.ledger.v1';
const _owner = 'owner.db';
const _desktop = 'ledger.db';
const _schema = '''
  PRAGMA user_version = 6;
  CREATE TABLE identity(binding TEXT NOT NULL) STRICT;
  CREATE TABLE entry(
    seq INTEGER PRIMARY KEY, kind TEXT NOT NULL, id TEXT NOT NULL,
    body TEXT NOT NULL, project TEXT, UNIQUE(kind,id)
  ) STRICT;
''';

/// Append-only offline identity boundary. No provider, configuration or live
/// transport is reachable here. Run on the single host's storage isolate.
final class OfflineLedger {
  OfflineLedger._(this._registry, this._state, this._raw);

  final OfflineLedgerRegistry _registry;
  _Json _state;
  String _raw;
  final _connections = <String, Database>{};
  _MessageRun? _activeMessage;
  bool _closed = false;
  bool _busy = false;
  List<int>? _verifiedVersions;
  final _viewBlocks = <int, (int, String)>{};
  final _roots = <Database, _JournalRoot>{};
  _BudgetBook? _verifiedBook;
  PricingSnapshot? _verifiedPricing;
  Map<String, _Json>? _verifiedTickets;
  int _snapshotTail = -1;
  int get replayedTail => _snapshotTail;
  late final Map<String, String> _projects = Map.unmodifiable(
    (_state['projects'] as Map).cast<String, String>(),
  );
  late final String _billingIdentity = _digest(_identity);
  bool Function()? _stop;
  void _checkStop() =>
      _require(_stop?.call() != true, 'Ledger verification stopped');

  Database get _db => _connections[_desktop]!;
  String get desktopId => _state['desktop'] as String;
  String get ledgerId => _state['ledger'] as String;
  int get recoveryEpoch => _state['epoch'] as int;
  int get hostGeneration => _state['generation'] as int;
  String get bootId => _state['boot'] as String;
  Map<String, String> get projects => _projects;
  String get _root => _state['root'] as String;
  late final String _identity = jsonEncode([
    _mode,
    desktopId,
    ledgerId,
    recoveryEpoch,
    projects,
    ?_state['budget'],
  ]);
  String _projectFile(String project) => 'project-${projects[project]!}.db';
  Iterable<String> get _files => [
    _owner,
    _desktop,
    ...projects.keys.map(_projectFile),
  ];

  static OfflineLedger create(
    Directory root,
    OfflineLedgerRegistry registry,
    Set<String> projects,
  ) {
    _require(registry.read() == null, 'Desktop already registered');
    _require(
      projects.isNotEmpty &&
          projects.every((id) => id.trim().isNotEmpty && id != '*'),
      'Invalid project set',
    );
    return _initialize(root, registry, projects);
  }

  static OfflineLedger _initialize(
    Directory root,
    OfflineLedgerRegistry registry,
    Set<String> ids, {
    OfflineLedger? source,
  }) {
    _require(root.listSync().isEmpty, 'Ledger directory must be empty');
    final path = root.resolveSymbolicLinksSync();
    final initial = <String, dynamic>{
      'mode': _mode,
      'priced': registry is OfflinePricingAuthority,
      'budget': _budgetProfile(registry),
      'clock': source?._state['clock'],
      'uncertain': source?._state['uncertain'],
      'root': path,
      'desktop': source?.desktopId ?? _id(),
      'ledger': _id(),
      'epoch': (source?.recoveryEpoch ?? 0) + 1,
      'projects': {for (final id in ids.toList()..sort()) id: _id()},
      'generation': (source?.hostGeneration ?? 0) + 1,
      'boot': _id(),
      'origins': [
        if (source != null) ...[
          ...source._state['origins'] as List,
          source._identity,
        ],
      ],
      'pending': source?._state['pending'],
      'files': <String, String>{},
    };
    // Reserve a fresh desktop before creating any files. A failed setup remains
    // fenced; it must never look like a second first use.
    final reservation = jsonEncode({'creating': initial});
    if (source == null) registry.replace(null, reservation);
    final host = OfflineLedger._(
      registry,
      initial,
      source?._raw ?? reservation,
    );
    try {
      for (final name in host._files) {
        final file = File(p.join(path, name))..createSync(exclusive: true);
        initial['files'][name] = registry.fileIdentity(file);
        host._connect(name, create: true);
      }
      if (source != null) {
        for (final row in source._entries()) {
          host._insert(host._db, row);
          if (row[4] != null) {
            host._insert(
              host._connections[host._projectFile(row[4] as String)]!,
              row,
            );
          }
        }
        source._verify();
        _require(
          _digest(host._entries()) == _digest(source._entries()),
          'Migration history mismatch',
        );
        _require(
          registry.permitsMigration(source._raw, path),
          'Retirement not confirmed',
        );
      }
      host._checkFiles();
      host._beginVerification();
      host._installProjection();
      host._publish({'checkpoint': host._checkpoint()});
      return host;
    } catch (_) {
      host.close();
      rethrow;
    }
  }

  static OfflineLedger open(
    Directory root,
    OfflineLedgerRegistry registry, {
    bool Function()? stopRequested,
  }) => _open(root, registry, false, stopRequested);

  /// Explicit recovery, never an open-on-error fallback. Project A, source
  /// journals, file bindings and the external anchor must all be intact.
  static OfflineLedger rebuild(
    Directory root,
    OfflineLedgerRegistry registry, {
    bool Function()? stopRequested,
  }) => _open(root, registry, true, stopRequested);

  static OfflineLedger _open(
    Directory root,
    OfflineLedgerRegistry registry,
    bool repair,
    bool Function()? stop,
  ) {
    final raw = registry.read();
    _require(raw != null, 'Missing desktop registration');
    final state = jsonDecode(raw!) as _Json;
    _require(
      state['mode'] == _mode &&
          state['priced'] == (registry is OfflinePricingAuthority) &&
          state['budget'] == _budgetProfile(registry) &&
          state['root'] == root.resolveSymbolicLinksSync(),
      'Inactive ledger',
    );
    final host = OfflineLedger._(registry, state, raw).._stop = stop;
    try {
      for (final name in host._files) {
        host._connect(name, create: false);
      }
      host._checkFiles();
      host._beginVerification();
      host._finishCheckpoint();
      if (host._dispatchEnabled) host._finishDispatchCheckpoint();
      host._verifyHistory(repair: repair);
      host._stop = null;
      host._verify();
      host._publish({'boot': _id(), 'generation': host.hostGeneration + 1});
      host._exclusive(host._finishReviews);
      if (host._dispatchEnabled) host._exclusive(host._recoverDispatch);
      return host;
    } catch (_) {
      host.close();
      rethrow;
    }
  }

  /// Only a verified, exclusively held source can create a new generation.
  /// The target is inert until the single registry swap retires the source.
  OfflineLedger migrate(Directory destination) => _exclusive(() {
    _require(
      !_dispatchEnabled,
      'Dispatch history requires independent migration',
    );
    final path = destination.resolveSymbolicLinksSync();
    _require(_registry.permitsMigration(_raw, path), 'Migration not approved');
    final next = _initialize(
      destination,
      _registry,
      projects.keys.toSet(),
      source: this,
    );
    close();
    return next;
  });

  void _checkFile(String name) {
    final file = File(p.join(_root, name));
    _require(
      FileSystemEntity.typeSync(file.path, followLinks: false) ==
              FileSystemEntityType.file &&
          file.resolveSymbolicLinksSync() == file.path &&
          _registry.fileIdentity(file) == _state['files'][name],
      'Unregistered ledger file',
    );
  }

  void _connect(String name, {required bool create}) {
    _checkFile(name);
    final db = sqlite3.open(p.join(_root, name), mode: OpenMode.readWrite);
    _connections[name] = db;
    if (create) db.select('PRAGMA journal_mode = WAL');
    db.execute('PRAGMA synchronous = FULL');
    // Mirrors are scanned sequentially. A full default cache per project
    // otherwise keeps hundreds of MiB resident long after verification.
    if (name != _desktop && name != _owner) {
      db.execute('PRAGMA cache_size = -256');
    }
    _require(
      db.select('PRAGMA journal_mode').single.values.first == 'wal' &&
          db.select('PRAGMA synchronous').single.values.first == 2,
      'Unsafe SQLite settings',
    );
    if (create) {
      db.execute(_schema);
      if (name == _desktop) db.execute(_projectionSchema);
      if (_dispatchEnabled && name != _desktop && name != _owner) {
        db.execute(_requestSchema);
      }
      db.execute('INSERT INTO identity VALUES (?)', [
        jsonEncode([_identity, name]),
      ]);
    }
    if (name == _owner) {
      try {
        db.execute('BEGIN IMMEDIATE');
      } on SqliteException {
        throw StateError('Cannot acquire desktop ownership');
      }
    }
    _checkFile(name);
  }

  void _checkFiles({bool schema = true}) {
    _require(!_closed && !_connections[_owner]!.autocommit, 'Lost ownership');
    for (final name in _files) {
      _checkFile(name);
      if (!schema) continue;
      final db = _connections[name]!;
      _require(
        db.userVersion == 6 &&
            db.select('SELECT binding FROM identity').single['binding'] ==
                jsonEncode([_identity, name]),
        'Invalid database identity',
      );
    }
  }

  List<List<Object?>> _entries([Database? db]) => [
    for (final r in (db ?? _db).select(
      'SELECT seq,kind,id,body,project FROM entry ORDER BY seq',
    ))
      r.values.toList(),
  ];

  void _insert(Database db, List<Object?> row) =>
      db.execute('INSERT INTO entry VALUES (?,?,?,?,?)', row);

  void _publish(_Json changes) {
    final next = {..._state, ...changes, 'revision': _id()};
    final encoded = jsonEncode(next);
    _registry.replace(_raw, encoded);
    _require(_registry.read() == encoded, 'Registration not confirmed');
    _state = next;
    _raw = encoded;
  }

  void _verify() {
    _require(
      !_closed &&
          _registry.read() == _raw &&
          _state['staged'] == null &&
          _state['dispatchStage'] == null &&
          _state['window'] == null &&
          _state['budget'] == _budgetProfile(_registry),
      'Unconfirmed or stale registration',
    );
    _checkFiles(schema: false);
    _checkVersions();
  }

  T _exclusive<T>(T Function() action) {
    _require(!_busy, 'Reentrant ledger operation');
    _busy = true;
    try {
      _verify();
      final result = action();
      if (!_closed) _verify();
      return result;
    } finally {
      _busy = false;
    }
  }

  // Precommit only the next digest. A failed acknowledgement cannot make an
  // older, internally consistent snapshot authoritative again.
  void _append(
    String kind,
    String id,
    String body, {
    String? project,
    void Function()? validate,
  }) {
    var changed = false;
    _db.execute('BEGIN IMMEDIATE');
    try {
      _verify();
      validate?.call();
      final row = [_next(_db, 'entry'), kind, id, body, project];
      _insert(_db, row);
      changed = true;
      if (kind == 'review') _reviewBoundary(ReviewStep.appended);
      if (kind != 'budgetTicket' ||
          !_addReservation(jsonDecode(body) as _Json)) {
        _changed(kind);
        _installProjection(review: kind == 'review');
      }
      _checkVersions();
      _publish({'staged': _checkpoint()});
      _checkVersions();
      _db.execute('COMMIT');
      if (kind == 'review') _reviewBoundary(ReviewStep.committed);
    } finally {
      if (!_db.autocommit) {
        _db.execute('ROLLBACK');
        if (changed) _resetVerification();
      }
    }
    _finishCheckpoint(live: true);
  }

  void _finishCheckpoint({bool live = false}) {
    final staged = _state['staged'];
    if (staged == null) return;
    _require(
      _registry.read() == _raw && _checkpoint() == staged,
      'Cannot prove staged commit',
    );
    if (_state['archiving'] != null) {
      _finishArchive();
      _checkVersions();
      _publish({'checkpoint': staged, 'staged': null, 'archiving': null});
      return;
    }
    final row = _db
        .select('SELECT * FROM entry ORDER BY seq DESC LIMIT 1')
        .single
        .values
        .toList();
    final project = row[4] as String?;
    if (project != null) {
      final db = _connections[_projectFile(project)]!;
      if (db.select('SELECT 1 FROM entry WHERE seq=?', [row.first]).isEmpty) {
        if (!live) _verifyMirror(project, before: row.first as int);
        _insert(db, row);
      }
      if (live) {
        final actual = db.select('SELECT * FROM entry WHERE seq=?', [
          row.first,
        ]);
        _require(
          actual.length == 1 &&
              _digest(actual.single.values.toList()) == _digest(row),
          'Invalid project acknowledgement',
        );
      } else {
        _verifyMirror(project);
      }
    }
    _checkFiles();
    _checkVersions();
    _require(_checkpoint() == staged, 'Unconfirmed project checkpoint');
    _publish({'checkpoint': staged, 'staged': null});
  }

  /// The marker itself is not a permit. Even two matching bound snapshots
  /// cannot distinguish a pre-send crash from rollback after handoff.
  String? get possiblySent => _exclusive(() => _state['pending'] as String?);

  String markPreparing(
    String project,
    String intent,
    String bindingDigest, {
    String? quoteId,
  }) => _exclusive(() {
    _require(!_dispatchEnabled, 'Use prepareDispatch');
    _require(
      _state['pending'] == null &&
          projects.containsKey(project) &&
          intent.isNotEmpty &&
          bindingDigest.isNotEmpty,
      'Cannot prepare intent',
    );
    if (_budgeted) _observeBudget();
    final marker = jsonEncode([
      _identity,
      bootId,
      project,
      intent,
      bindingDigest,
      ?quoteId,
    ]);
    final prior = _db.select(
      "SELECT id FROM entry WHERE kind='bound' AND (id=? OR json_extract(body, '\$[5]')=?)",
      [intent, quoteId],
    );
    _require(prior.isEmpty, 'Already bound');
    _append(
      'bound',
      intent,
      marker,
      project: project,
      validate: () {
        _checkPricingForPreparation(project, quoteId);
        if (_budgeted) _checkTicket(project, intent, bindingDigest, quoteId);
      },
    );
    _publish({'pending': marker});
    return marker;
  });

  /// Only externally reconciled evidence may retire this exact marker. The
  /// synchronous handoff path must never call into registry storage.
  void confirmSync(String marker, String proof) => _exclusive(() {
    _require(!_dispatchEnabled, 'Dispatch requires project acknowledgements');
    final binding = _db.select(
      "SELECT id,project FROM entry WHERE kind='bound' AND body=?",
      [marker],
    );
    _require(binding.length == 1, 'Unknown preparation');
    final id = binding.single['id'] as String;
    final body = jsonEncode([marker, proof]);
    final prior = _db.select(
      "SELECT body FROM entry WHERE kind='synced' AND id=?",
      [id],
    );
    if (prior.isNotEmpty) {
      _require(prior.single['body'] == body, 'Conflicting confirmation');
      if (_state['pending'] != marker) return;
    } else {
      _require(
        _state['pending'] == marker &&
            proof.isNotEmpty &&
            _registry.confirmsSync(marker, proof),
        'Unverified sync',
      );
      _append('synced', id, body, project: binding.single['project'] as String);
    }
    _verify();
    _publish({'pending': null});
  });

  void close() {
    if (_closed) return;
    _closed = true;
    _resetVerification();
    _activeMessage?.cancel.cancel('closed');
    for (final db in _connections.values.toList().reversed) {
      db.close();
    }
  }
}
