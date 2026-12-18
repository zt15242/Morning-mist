part of 'project_store.dart';

// A single temporary team and a fixed, acyclic plan per project. All payloads
// live outside the event log. The SQL tables contain only registered versions.
const _teamSchema = '''
  CREATE TABLE IF NOT EXISTS team_scope(
    revision INTEGER PRIMARY KEY, principal TEXT NOT NULL, policy TEXT NOT NULL,
    manifest TEXT NOT NULL, digest TEXT NOT NULL, created INTEGER NOT NULL
  );
  CREATE TABLE IF NOT EXISTS team_step(
    task TEXT PRIMARY KEY REFERENCES task(id), member TEXT NOT NULL
  );
  CREATE TABLE IF NOT EXISTS team_dispatch(
    key TEXT PRIMARY KEY, context TEXT NOT NULL
  );
  CREATE TABLE IF NOT EXISTS team_artifact(
    seq INTEGER PRIMARY KEY REFERENCES event(seq), task TEXT NOT NULL REFERENCES task(id),
    revision INTEGER NOT NULL, epoch INTEGER NOT NULL, version INTEGER NOT NULL,
    digest TEXT NOT NULL UNIQUE, blob TEXT NOT NULL, author TEXT NOT NULL,
    context TEXT NOT NULL, created INTEGER NOT NULL, UNIQUE(task,revision,version)
  );
  CREATE TABLE IF NOT EXISTS team_approval(
    digest TEXT PRIMARY KEY REFERENCES team_artifact(digest),
    seq INTEGER NOT NULL REFERENCES event(seq), principal TEXT NOT NULL
  );
  CREATE TABLE IF NOT EXISTS team_thread(
    id TEXT PRIMARY KEY, revision INTEGER NOT NULL, source TEXT NOT NULL,
    issue TEXT NOT NULL, deadline INTEGER NOT NULL, state TEXT NOT NULL,
    rounds INTEGER NOT NULL, waiting TEXT, UNIQUE(revision,source,issue)
  );
  CREATE TABLE IF NOT EXISTS team_message(
    seq INTEGER PRIMARY KEY REFERENCES event(seq), id TEXT UNIQUE NOT NULL,
    thread TEXT NOT NULL REFERENCES team_thread(id), sender TEXT NOT NULL,
    recipient TEXT NOT NULL, recipient_epoch INTEGER NOT NULL,
    kind TEXT NOT NULL, reply_to TEXT, expected TEXT NOT NULL, blob TEXT NOT NULL,
    created INTEGER NOT NULL
  );
  PRAGMA user_version = 4;
''';

// Preserve original thread and message IDs (including reply chains). The
// first message pins both participants even when the latest reply reversed them.
void _upgradeTeam(ProjectStore store) {
  final db = store._db;
  if (!db
      .select('PRAGMA table_info(team_thread)')
      .any((r) => r['name'] == 'ba_epoch')) {
    db.execute('''
      ALTER TABLE team_message RENAME TO old_message;
      ALTER TABLE team_thread RENAME TO old_thread;
      CREATE TABLE team_thread(
        id TEXT PRIMARY KEY, revision INTEGER NOT NULL, source TEXT NOT NULL,
        issue TEXT NOT NULL, deadline INTEGER NOT NULL, state TEXT NOT NULL,
        rounds INTEGER NOT NULL, waiting TEXT, ba_epoch INTEGER NOT NULL,
        impl_epoch INTEGER NOT NULL, UNIQUE(revision,source,issue,ba_epoch,impl_epoch)
      );
      INSERT INTO team_thread SELECT t.*,
        CASE WHEN e.task='team.requirements' THEN e.epoch ELSE m.recipient_epoch END,
        CASE WHEN e.task='team.candidate' THEN e.epoch ELSE m.recipient_epoch END
        FROM old_thread t JOIN old_message m ON m.seq=(SELECT min(seq) FROM old_message WHERE thread=t.id)
        JOIN event e ON e.seq=m.seq;
      CREATE TABLE team_message(
        seq INTEGER PRIMARY KEY REFERENCES event(seq), id TEXT UNIQUE NOT NULL,
        thread TEXT NOT NULL REFERENCES team_thread(id), sender TEXT NOT NULL,
        recipient TEXT NOT NULL, recipient_epoch INTEGER NOT NULL,
        kind TEXT NOT NULL, reply_to TEXT, expected TEXT NOT NULL, blob TEXT NOT NULL,
        created INTEGER NOT NULL
      );
      INSERT INTO team_message SELECT * FROM old_message;
      DROP TABLE old_message;
      DROP TABLE old_thread;
      UPDATE team_thread SET state='archived',waiting=NULL WHERE state IN ('open','resolved') AND
        (ba_epoch!=(SELECT epoch FROM task WHERE id='team.requirements') OR
         impl_epoch!=(SELECT epoch FROM task WHERE id='team.candidate'));
    ''');
  }
  db.execute('''
    CREATE TABLE IF NOT EXISTS team_delivery(
      key TEXT PRIMARY KEY REFERENCES team_dispatch(key), call_id TEXT UNIQUE NOT NULL REFERENCES model_call(id),
      response TEXT NOT NULL, binding TEXT NOT NULL, state TEXT NOT NULL, artifact TEXT REFERENCES team_artifact(digest)
    );
    CREATE TABLE IF NOT EXISTS team_attempt(
      seq INTEGER PRIMARY KEY REFERENCES event(seq), task TEXT NOT NULL REFERENCES task(id),
      condition TEXT NOT NULL, submission TEXT NOT NULL, streak INTEGER NOT NULL,
      UNIQUE(task,condition,submission)
    );
    PRAGMA user_version=5;
  ''');
  if (store.projectId == RebateRuntime._project) {
    // V4 could settle successfully while losing the proposal. There is no
    // reply to replay in that case and no proof authorizing a new request.
    final submitted = {
      for (final row in db.select('SELECT context FROM team_artifact'))
        (jsonDecode(row['context'] as String) as List)[1],
    };
    for (final row in db.select('''
      SELECT a.* FROM action a JOIN team_dispatch t ON t.key=a.dispatch_key
      JOIN task s ON s.id=a.task AND s.epoch=a.epoch AND s.revision=a.revision
      WHERE a.state='completed' AND NOT EXISTS (SELECT 1 FROM team_delivery d WHERE d.key=t.key)
    ''')) {
      if (!submitted.contains(row['dispatch_key'])) {
        store._event(
          ProjectStore._target(row),
          'missingReply',
          subject: row['dispatch_key'] as String,
        );
      }
    }
  }
  // A queued pre-upgrade request may have a different wire contract. Only
  // never-started work may be replaced; uncertain starts retain their holds.
  if (db.select('SELECT 1 FROM team_scope').isNotEmpty) {
    for (final ticket in store.ready()) {
      if (!_validTeamTicket(store, ticket)) store._freeze(ticket.target.task);
    }
  }
}

Set<String> _affected(String task) => {
  task,
  if (task == TeamStep.plan.task) TeamStep.requirements.task,
  if (task == TeamStep.plan.task || task == TeamStep.requirements.task) ...[
    TeamStep.expectation.task,
    TeamStep.candidate.task,
  ],
  if (TeamStep.values.any((s) => s.task == task && s != TeamStep.summary)) ...[
    TeamStep.review.task,
    TeamStep.summary.task,
  ],
};

int _committed(Database db) =>
    db.select('''
  SELECT coalesce(sum(CASE WHEN state IN ('queued','active')
    THEN max(spent,units) ELSE spent END),0) AS total FROM action
''').single['total']
        as int;

bool _teamTask(Database db, String task) =>
    db.select('SELECT 1 FROM team_step WHERE task=?', [task]).isNotEmpty;

String _contentDigest(String text) =>
    sha256.convert(utf8.encode(text)).toString();

// Content-addressed, private to the project. Neither a source locator nor any
// field in a proposal is ever used as a path. Orphans are not discoverable via
// the broker, even if the registration transaction fails.
extension _ManagedContent on ProjectStore {
  File _file(String digest) {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(digest) ||
        FileSystemEntity.typeSync(_files.path, followLinks: false) !=
            FileSystemEntityType.directory) {
      throw StateError('MATERIAL_INVALID');
    }
    return File('${_files.path}/$digest');
  }

  String _put(String text) {
    if (text.trim().isEmpty || utf8.encode(text).length > 1024 * 1024) {
      throw StateError('INVALID_CONTENT');
    }
    final digest = _contentDigest(text);
    if (FileSystemEntity.typeSync(_files.path, followLinks: false) ==
        FileSystemEntityType.notFound) {
      _files.createSync();
    }
    final dest = _file(digest);
    if (FileSystemEntity.typeSync(dest.path, followLinks: false) ==
        FileSystemEntityType.notFound) {
      final dir = _files.createTempSync('stage-');
      try {
        final temp = File('${dir.path}/payload')
          ..writeAsStringSync(text, flush: true);
        if (_contentDigest(temp.readAsStringSync()) != digest) {
          throw StateError('MATERIAL_INVALID');
        }
        temp.renameSync(dest.path);
      } finally {
        dir.deleteSync(recursive: true);
      }
    }
    _read(digest);
    return digest;
  }

  String _read(String digest) {
    final file = _file(digest);
    if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        file.lengthSync() > 1024 * 1024) {
      throw StateError('MATERIAL_INVALID');
    }
    final bytes = file.readAsBytesSync();
    if (sha256.convert(bytes).toString() != digest) {
      throw StateError('MATERIAL_INVALID');
    }
    return utf8.decode(bytes);
  }
}

enum TeamStep {
  plan(TeamRole.pm),
  requirements(TeamRole.ba),
  candidate(TeamRole.implementation),
  expectation(TeamRole.qa),
  review(TeamRole.qa),
  summary(TeamRole.pm);

  const TeamStep(this.role);
  final TeamRole role;
  String get task => 'team.$name';
}

/// Only an identified project principal can supply these reviewed excerpts.
/// Raw documents, worked examples and exports are never blind inputs.
enum SourceKind { rule, sample, criterion, reference }

typedef ConfirmedSource = ({
  String locator,
  int version,
  String text,
  SourceKind kind,
  Set<TeamRole> readers,
});

typedef _Json = Map<String, Object?>;

final class _Scope {
  _Scope(this.store, {int? at}) {
    final row = db.select(
      'SELECT * FROM team_scope WHERE (? IS NULL OR revision=?) ORDER BY revision DESC LIMIT 1',
      [at, at],
    ).single;
    revision = row['revision'] as int;
    principal = row['principal'] as String;
    policy = row['policy'] as String;
    manifest = jsonDecode(row['manifest'] as String) as _Json;
    digest = row['digest'] as String;
    if (digest !=
        _hash([store.projectId, revision, principal, policy, manifest])) {
      throw StateError('MATERIAL_INVALID');
    }
  }
  final ProjectStore store;
  Database get db => store._db;
  late final int revision;
  late final String principal, policy, digest;
  late final _Json manifest;
  Iterable<_Json> get sources => (manifest['sources'] as List).cast<_Json>();
  String member(TeamRole role) =>
      (manifest['members'] as Map)[role.name] as String;

  TaskRef target(TeamStep step) {
    final row = db.select('SELECT * FROM task WHERE id=?', [step.task]).single;
    if (row['owner'] != member(step.role) || row['revision'] != revision) {
      throw StateError('STALE_TARGET');
    }
    if (store._blocked(step.task)) throw StateError('BLOCKED');
    return (task: step.task, revision: revision, epoch: row['epoch'] as int);
  }

  void check(TeamStep step, TaskRef ref) {
    if (ref != target(step)) throw StateError('STALE_TARGET');
  }

  List<_Json> visible(TeamRole role) => [
    for (final source in sources)
      if ((source['readers'] as List).contains(role.name) &&
          (role != TeamRole.qa || source['kind'] != SourceKind.reference.name))
        {
          'ref': source['ref'],
          'kind': source['kind'],
          'version': source['version'],
          'text': store._read(source['blob'] as String),
        },
  ];

  // Version allocation and audit span all epochs. Eligibility does not: a
  // change to any upstream assignment invalidates its entire dependency path.
  Row? lastVersion(TeamStep step) => db.select(
    'SELECT * FROM team_artifact WHERE task=? AND revision=? ORDER BY version DESC LIMIT 1',
    [step.task, revision],
  ).firstOrNull;

  Row? latest(TeamStep step) {
    final row = lastVersion(step);
    if (row == null) return null;
    for (final change in db.select(
      "SELECT task FROM event WHERE revision=? AND seq>? AND kind IN ('reassigned','revoked')",
      [revision, row['seq']],
    )) {
      if (_affected(change['task'] as String).contains(step.task)) return null;
    }
    return row;
  }

  // A rejected version remains useful as correction evidence after an
  // implementation handoff, but cannot serve as an accepted dependency.
  ({Row candidate, Row review})? returned() {
    final candidate = lastVersion(TeamStep.candidate),
        review = lastVersion(TeamStep.review);
    if (candidate == null || review == null) return null;
    final body = verifiedBody(review);
    if (body['candidate'] != candidate['digest'] ||
        body['passed'] != false ||
        body['seal'] != latest(TeamStep.expectation)?['digest'] ||
        review['epoch'] !=
            db.select('SELECT epoch FROM task WHERE id=?', [
              TeamStep.review.task,
            ]).single['epoch']) {
      return null;
    }
    return (candidate: candidate, review: review);
  }

  /// Verify the immutable envelope as well as the bytes. Reassignment of
  /// either the reviewer or the author invalidates downstream work.
  _Json artifact(TeamStep step, {bool approved = false}) {
    final ref = target(step);
    final row = latest(step);
    if (row == null) throw StateError('DEPENDENCY_MISSING');
    if (row['epoch'] != ref.epoch || row['author'] != member(step.role)) {
      throw StateError('STALE_TARGET');
    }
    final body = verifiedBody(row);
    final hash = row['digest'] as String;
    if (approved &&
        db.select(
          'SELECT 1 FROM team_approval WHERE digest=? AND principal=?',
          [hash, principal],
        ).isEmpty) {
      throw StateError('CONFIRMATION_REQUIRED');
    }
    return {'digest': hash, 'version': row['version'], 'body': body};
  }

  _Json verifiedBody(Row row) {
    final hash = _hash([
      digest,
      row['task'],
      row['revision'],
      row['epoch'],
      row['version'],
      row['author'],
      row['context'],
      row['blob'],
    ]);
    if (hash != row['digest']) throw StateError('MATERIAL_INVALID');
    return jsonDecode(store._read(row['blob'] as String)) as _Json;
  }
}
