import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'mail_alert_signature.dart';
import 'mail_models.dart';
import 'mail_store.dart';

typedef _AutomaticWork = ({
  MailIncident incident,
  MailMessage source,
  MailAlertSignature? alert,
});

class MailController extends ChangeNotifier {
  MailController({
    required this._gateway,
    required this._investigator,
    MailStorage? storage,
    DateTime Function()? now,
  }) : _store = storage ?? MailStore(),
       _now = now ?? DateTime.now;

  final MailGateway _gateway;
  final MailInvestigator _investigator;
  final MailStorage _store;
  final DateTime Function() _now;
  final _random = Random.secure();
  String _id() => List.generate(
    16,
    (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  MailSnapshot _state = const MailSnapshot();
  List<MailAccount> get accounts => List.unmodifiable(_state.accounts);
  List<MailMessage> get messages => List.unmodifiable(_state.messages);
  List<MailRule> get rules => List.unmodifiable(_state.rules);
  List<MailIncident> get incidents => List.unmodifiable(_state.incidents);
  int get unreadCount {
    final incoming = {
      for (final a in _state.accounts)
        for (final f in a.folders)
          if (f.incoming) (a.id, f.id),
    };
    return _state.messages
        .where((m) => m.unread && incoming.contains((m.accountId, m.folderId)))
        .length;
  }

  final _folderProgress = <String, ({String name, int index, int count})>{};
  ({String name, int index, int count})? folderProgress(String id) =>
      _folderProgress[id];
  Map<String, String> get projects => _investigator.projects;
  Future<Map<String, String>> skills(String path) async {
    if (!projects.containsKey(path)) return const {};
    return _investigator.skills(path);
  }

  bool _disposed = false, _loading = true, _connecting = false, _ready = false;
  bool get loading => _loading;
  bool get loadFailed => !_loading && !_ready;
  bool get connecting => _connecting;
  MailFailure? _error;
  MailFailure? get error => _error;
  final _errors = <String, MailFailure>{};
  Map<String, MailFailure> get errors => Map.unmodifiable(_errors);
  final _busy = <String, ({int done, int? remaining})>{};
  bool syncing(String accountId) => _busy.containsKey(accountId);
  ({int done, int? remaining})? progress(String accountId) => _busy[accountId];

  final _timers = <String, Timer>{};
  final _generation = <String, int>{};
  final _changing = <String>{};
  Future<void>? _startup;
  Future<void> _writes = Future.value();
  Future<void> _jobs = Future.value();

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  MailAccount? _account(String id) =>
      _state.accounts.where((a) => a.id == id).firstOrNull;
  MailIncident? _incident(String id) =>
      _state.incidents.where((i) => i.id == id).firstOrNull;
  MailMessage? _message(String key) =>
      _state.messages.where((m) => m.key == key).firstOrNull;
  MailRule? _rule(String id) =>
      _state.rules.where((r) => r.id == id).firstOrNull;

  Future<void> start() {
    if (_disposed) return Future.value();
    if (loadFailed) {
      _loading = true;
      _error = null;
      _notify();
    }
    return _startup ??= _load();
  }

  Future<void> _load() async {
    try {
      final saved = await _store.load();
      if (_disposed) return;
      // Never retry an interrupted, potentially billable investigation on boot.
      if (saved.incidents.any((i) => i.status == MailStatus.investigating)) {
        _state = saved.copyWith(
          incidents: [
            for (final i in saved.incidents)
              if (i.status == MailStatus.investigating)
                _withStatus(i, MailStatus.failed)
              else
                i,
          ],
        );
        await _store.save(_state);
      } else {
        _state = saved;
      }
      _ready = true;
    } on Object catch (e) {
      // In particular, a missing key is not an empty inbox to overwrite.
      _error = e is MailException ? e.reason : MailFailure.storage;
      _startup = null;
    } finally {
      _loading = false;
      _notify();
    }
    if (!_ready || _disposed) return;
    await Future.wait([
      for (final a in accounts)
        if (a.enabled && a.intervalMinutes > 0) _syncAccount(a.id),
    ]);
  }

  bool _reject([MailFailure failure = MailFailure.configuration]) {
    if (!_disposed) {
      _error = failure;
      _notify();
    }
    return false;
  }

  // Network readers run independently. Mutations always start from the last
  // durable version, including any local flag edits made during a fetch.
  Future<bool> _commit(MailSnapshot? Function(MailSnapshot) change) {
    final result = _writes.then((_) async {
      if (_disposed || !_ready) return false;
      try {
        final snapshot = change(_state);
        if (snapshot == null) return false;
        await _store.save(snapshot);
        if (_disposed) return false;
        _state = snapshot;
        _error = null;
        _notify();
        return true;
      } on MailException catch (e) {
        return _reject(e.reason);
      } on Object {
        return _reject(MailFailure.storage);
      }
    });
    _writes = result.then((_) {});
    return result;
  }

  void _schedule(String id) {
    _timers.remove(id)?.cancel();
    final a = _account(id);
    if (_disposed ||
        a == null ||
        !a.enabled ||
        a.intervalMinutes <= 0 ||
        _changing.contains(id)) {
      return;
    }
    if (_errors[id] == MailFailure.credentials ||
        _errors[id] == MailFailure.configuration) {
      return;
    }
    _timers[id] = Timer(
      Duration(minutes: a.intervalMinutes),
      () => unawaited(_syncAccount(id)),
    );
  }

  Future<bool> connect({
    required MailProvider provider,
    required String email,
    required String credential,
    required String clientId,
    required int days,
    required int intervalMinutes,
  }) async {
    if (!_ready || _disposed || connecting) return false;
    if (days <= 0 || intervalMinutes < 0) return _reject();
    _connecting = true;
    _error = null;
    _notify();
    try {
      final result = await _gateway.connect(
        provider: provider,
        email: email.trim(),
        credential: credential,
        clientId: clientId.trim(),
      );
      final old = _account(result.id);
      final fresh = result.copyWith(
        days: days,
        intervalMinutes: intervalMinutes,
        enabled: true,
        reset: true,
      );
      final saved = await _commit((s) {
        if (old != null &&
            (old.provider != result.provider ||
                old.email.toLowerCase() != result.email.toLowerCase())) {
          throw const MailException(MailFailure.configuration);
        }
        return s.copyWith(
          accounts: [
            for (final a in s.accounts)
              if (a.id != fresh.id) a,
            fresh,
          ],
        );
      });
      if (!saved) {
        if (old == null) await _gateway.disconnect(fresh);
        return false;
      }
      _generation[fresh.id] = (_generation[fresh.id] ?? 0) + 1;
      _errors.remove(fresh.id);
      unawaited(_syncAccount(fresh.id));
      return true;
    } on MailException catch (e) {
      return _reject(e.reason);
    } on Object {
      return _reject(MailFailure.network);
    } finally {
      _connecting = false;
      _notify();
    }
  }

  Future<bool> updateAccount(MailAccount account) async {
    final id = account.id;
    if (account.days <= 0 ||
        account.intervalMinutes < 0 ||
        _account(id) == null ||
        !_changing.add(id)) {
      return _reject();
    }
    _generation[id] = (_generation[id] ?? 0) + 1;
    _timers.remove(id)?.cancel();
    try {
      return await _commit(
        (s) => s.copyWith(
          accounts: [
            for (final a in s.accounts)
              if (a.id != id)
                a
              else
                a.copyWith(
                  days: account.days,
                  reset: a.days != account.days,
                  enabled: account.enabled,
                  intervalMinutes: account.intervalMinutes,
                ),
          ],
        ),
      );
    } finally {
      _changing.remove(id);
      _schedule(id);
    }
  }

  Future<bool> disconnect(String accountId) async {
    final a = _account(accountId);
    if (a == null || !_changing.add(accountId)) return false;
    _generation[accountId] = (_generation[accountId] ?? 0) + 1;
    _timers.remove(accountId)?.cancel();
    try {
      await _gateway.disconnect(a);
      _errors.remove(accountId);
      return await _commit((s) {
        final keys = {
          for (final m in s.messages)
            if (m.accountId == accountId) m.key,
        };
        return s.copyWith(
          accounts: s.accounts.where((v) => v.id != accountId).toList(),
          messages: s.messages.where((m) => !keys.contains(m.key)).toList(),
          rules: s.rules.where((r) => r.accountId != accountId).toList(),
          incidents: s.incidents
              .where((i) => !i.messageKeys.any(keys.contains))
              .toList(),
        );
      });
    } on Object {
      return _reject(MailFailure.storage);
    } finally {
      _changing.remove(accountId);
      _schedule(accountId);
    }
  }

  Future<void> sync([String? accountId]) async {
    if (!_ready || _disposed) return;
    await Future.wait([
      for (final a in accounts)
        if (a.enabled && (accountId == null || a.id == accountId))
          _syncAccount(a.id),
    ]);
  }

  Future<void> _syncAccount(String id) async {
    final initial = _account(id);
    if (_disposed ||
        _changing.contains(id) ||
        initial == null ||
        !initial.enabled ||
        syncing(id)) {
      return;
    }
    _busy[id] = (done: 0, remaining: null);
    _timers.remove(id)?.cancel();
    _errors.remove(id);
    final generation = _generation[id];
    bool current() =>
        !_disposed &&
        !_changing.contains(id) &&
        _generation[id] == generation &&
        _account(id)?.enabled == true;
    _notify();
    try {
      final gateway = _gateway;
      final previousFolders = {for (final f in initial.folders) f.id: f};
      var discovered = initial.folders;
      if (gateway is MailFolderGateway) {
        try {
          final listed = await gateway.listFolders(initial);
          if (!listed.any((f) => f.inbox) ||
              listed.map((f) => f.id).toSet().length != listed.length ||
              listed.any((f) => f.id.isEmpty || f.inbox != (f.id == 'inbox'))) {
            throw const MailException(MailFailure.invalidResponse);
          }
          discovered = [MailFolder.primary, ...listed.where((f) => !f.inbox)];
        } on MailException catch (e) {
          if (e.reason != MailFailure.invalidResponse &&
              e.reason != MailFailure.network) {
            rethrow;
          }
          if (!current()) return;
          _errors[id] = e.reason;
        }
      }
      if (!current()) return;
      final folderIds = discovered.map((f) => f.id).toSet();
      final folders = [
        for (final f in discovered)
          f.withSync(
            f.inbox ? initial.cursor : previousFolders[f.id]?.cursor,
            previousFolders[f.id]?.ready == true ||
                (f.inbox &&
                    initial.lastSync != null &&
                    previousFolders[f.id]?.cursor == null),
          ),
      ];
      for (var index = 0; index < folders.length && current(); index++) {
        final target = folders[index];
        var done = !target.ready && target.cursor != null
            ? _state.messages
                  .where((m) => m.accountId == id && m.folderId == target.id)
                  .length
            : 0;
        _busy[id] = (done: done, remaining: null);
        if (folders.length > 1) {
          _folderProgress[id] = (
            name: target.inbox ? '' : target.name,
            index: index + 1,
            count: folders.length,
          );
        }
        _notify();
        try {
          while (current()) {
            final account = _account(id)!;
            final folder = folders[index];
            final local = folder.inbox
                ? account
                : account.copyWith(reset: true).copyWith(cursor: folder.cursor);
            final activeRules = _state.rules;
            final page = gateway is MailFolderGateway
                ? await gateway.sync(local, folderId: folder.id)
                : await gateway.sync(local);
            if (!current()) return;
            if (page.cursor.isEmpty ||
                page.more && page.cursor == local.cursor ||
                page.messages.any((m) => m.accountId != id || m.id.isEmpty)) {
              throw const MailException(MailFailure.invalidResponse);
            }
            final work = <_AutomaticWork>[];
            final saved = await _commit((s) {
              if (!current()) return null;
              final previous = {for (final m in s.messages) m.key: m};
              final removed = page.removedIds.toSet();
              final now = _now();
              final nowSeconds = now.millisecondsSinceEpoch ~/ 1000;
              final spent = {...s.alertExpiries}
                ..removeWhere((_, expiry) => expiry <= nowSeconds);
              final start = now.subtract(Duration(days: account.days));
              final baseline =
                  page.reset || folder.cursor == null || !folder.ready;
              folders[index] = folder.withSync(
                page.cursor,
                !page.more || !baseline,
              );
              final next = account.copyWith(
                cursor: folder.inbox ? page.cursor : account.cursor,
                lastSync:
                    !page.more &&
                        index == folders.length - 1 &&
                        !_errors.containsKey(id)
                    ? now
                    : null,
                folders: List.unmodifiable(folders),
              );
              final incidents = [...s.incidents];
              final all = <String, MailMessage>{
                for (final m in s.messages)
                  if (m.accountId != id ||
                      folderIds.contains(m.folderId) &&
                          !m.received.isBefore(start) &&
                          (m.folderId != folder.id ||
                              !page.reset && !removed.contains(m.id)))
                    m.key: m,
              };
              final incoming = [
                for (final m in page.messages) m.copyWith(folderId: folder.id),
              ]..sort((a, b) => a.received.compareTo(b.received));
              for (final m in incoming) {
                if (removed.contains(m.id) || m.received.isBefore(start)) {
                  continue;
                }
                final old = all[m.key] ?? previous[m.key];
                all[m.key] = old == null
                    ? m
                    : m.copyWith(unread: old.unread, starred: old.starred);
                if (!folder.incoming) continue;
                final rule = s.rules
                    .where((r) => r.enabled && r.matches(m))
                    .firstOrNull;
                if (rule == null) continue;
                // Consume authentic events with the cursor, including baseline,
                // merged and over-budget deliveries. Never let a forgery spend an ID.
                final proof = rule.signedAlert(m, account.email);
                final alert = proof != null && proof.freshAt(now)
                    ? proof
                    : null;
                if (alert != null) {
                  final expiry = spent[alert.event];
                  spent[alert.event] = max(expiry ?? 0, alert.expires);
                  if (expiry != null) continue;
                }
                // Never retroactively apply a rule enabled or edited mid-request.
                if (baseline ||
                    old != null ||
                    !activeRules.contains(rule) ||
                    incidents.any((i) => i.messageKeys.contains(m.key))) {
                  continue;
                }
                _route(incidents, rule, m, alert, all, work, now);
              }
              final messages = all.values.toList()
                ..sort((a, b) => b.received.compareTo(a.received));
              return s.copyWith(
                accounts: [for (final a in s.accounts) a.id == id ? next : a],
                messages: messages,
                alertExpiries: Map.unmodifiable(spent),
                incidents: [
                  for (final i in incidents)
                    if (i.messageKeys.any(all.containsKey)) i,
                ],
              );
            });
            if (!current()) return;
            if (!saved) throw const MailException(MailFailure.storage);
            if (page.more) {
              done =
                  (page.reset ? 0 : done) +
                  (page.progress?.processed ?? page.messages.length);
              _busy[id] = (done: done, remaining: page.progress?.remaining);
              _notify();
            }
            for (final job in work) {
              _enqueue(job.incident, generation, automatic: job);
            }
            if (!page.more) break;
          }
        } on MailException catch (e) {
          if (!current()) return;
          if (e.reason != MailFailure.invalidResponse &&
              e.reason != MailFailure.network) {
            rethrow;
          }
          _errors[id] = e.reason;
        }
      }
    } on Object catch (e) {
      if (current()) {
        _errors[id] = e is MailException ? e.reason : MailFailure.network;
      }
    } finally {
      _busy.remove(id);
      _folderProgress.remove(id);
      _schedule(id);
      _notify();
    }
  }

  void _route(
    List<MailIncident> incidents,
    MailRule rule,
    MailMessage mail,
    MailAlertSignature? alert,
    Map<String, MailMessage> messages,
    List<_AutomaticWork> work,
    DateTime now,
  ) {
    // A display name, an address match or a forwarded authentication header
    // alone cannot cause code to be read or information to leave this machine.
    final eligible =
        (mail.verified || alert != null) &&
        rule.action != MailAction.notify &&
        rule.sender.trim().isNotEmpty &&
        (rule.action == MailAction.summary ||
            projects.containsKey(rule.project));
    if (rule.mergeMinutes > 0) {
      final index = incidents.indexWhere((i) {
        if (i.rule.id != rule.id ||
            i.rule.project != rule.project ||
            i.rule.action != rule.action ||
            i.rule.skill != rule.skill ||
            i.rule.verificationKey != rule.verificationKey ||
            (i.status != MailStatus.notified) != eligible ||
            i.status == MailStatus.failed) {
          return false;
        }
        final last = messages[i.messageKeys.last];
        if (last == null ||
            last.accountId != mail.accountId ||
            last.verified != mail.verified ||
            last.sender.toLowerCase() != mail.sender.toLowerCase() ||
            last.subject.trim() != mail.subject.trim()) {
          return false;
        }
        final elapsed = mail.received.difference(last.received);
        return !elapsed.isNegative &&
            elapsed < Duration(minutes: rule.mergeMinutes);
      });
      if (index >= 0) {
        final i = incidents.removeAt(index);
        incidents.insert(
          0,
          _withStatus(i, i.status, keys: [...i.messageKeys, mail.key]),
        );
        return;
      }
    }
    final midnight = DateTime(now.year, now.month, now.day);
    final spent = incidents
        .where(
          (i) =>
              i.rule.id == rule.id &&
              i.status != MailStatus.notified &&
              !i.created.isBefore(midnight),
        )
        .length;
    final incident = MailIncident(
      id: _id(),
      messageKeys: List.unmodifiable([mail.key]),
      rule: rule,
      created: now,
      status: eligible && spent < rule.dailyLimit
          ? MailStatus.investigating
          : MailStatus.notified,
    );
    incidents.insert(0, incident);
    if (incident.status == MailStatus.investigating) {
      work.add((incident: incident, source: mail, alert: alert));
    }
  }

  Future<bool> mark(MailMessage message, {bool? unread, bool? starred}) =>
      _commit((s) {
        if (_message(message.key) == null) return null;
        return s.copyWith(
          messages: [
            for (final m in s.messages)
              if (m.key == message.key)
                m.copyWith(unread: unread, starred: starred)
              else
                m,
          ],
        );
      });

  MailRule _copyRule(MailRule r, bool enabled) => MailRule(
    id: r.id.isEmpty ? _id() : r.id,
    name: r.name.trim(),
    action: r.action,
    accountId: r.accountId,
    sender: r.sender.trim(),
    subject: r.subject.trim(),
    body: r.body.trim(),
    exclude: r.exclude.trim(),
    verificationKey: r.verificationKey.trim(),
    project: r.project,
    skill: r.skill,
    mergeMinutes: r.mergeMinutes,
    dailyLimit: r.dailyLimit,
    enabled: enabled,
  );

  Future<bool> saveRule(MailRule rule) async {
    final r = _copyRule(rule, rule.enabled);
    if (r.name.isEmpty ||
        r.verificationKey.isNotEmpty &&
            !MailAlertSignature.validKey(r.verificationKey) ||
        r.mergeMinutes < 0 ||
        r.dailyLimit < 1 ||
        r.sender.isEmpty && r.subject.isEmpty && r.body.isEmpty ||
        r.action != MailAction.notify &&
            !RegExp(r'^[^\s<>@]+@[^\s<>@]+$').hasMatch(r.sender) ||
        r.action == MailAction.investigate && r.project == null ||
        r.action != MailAction.investigate &&
            (r.project != null || r.skill != null)) {
      return _reject();
    }
    return _commit((s) {
      if (r.accountId != null && _account(r.accountId!) == null ||
          r.enabled && r.project != null && !projects.containsKey(r.project) ||
          rule.id.isNotEmpty && _rule(rule.id) == null) {
        throw const MailException(MailFailure.configuration);
      }
      return s.copyWith(
        rules: [
          for (final item in s.rules) item.id == r.id ? r : item,
          if (rule.id.isEmpty) r,
        ],
      );
    });
  }

  Future<bool> enableRule(String id, bool enabled) async {
    final rule = _rule(id);
    if (rule == null) return false;
    return saveRule(_copyRule(rule, enabled));
  }

  Future<bool> removeRule(String id) => _commit(
    (s) => _rule(id) == null
        ? null
        : s.copyWith(rules: s.rules.where((r) => r.id != id).toList()),
  );

  Future<MailIncident?> investigate(
    MailMessage message, {
    required String project,
    String? skill,
  }) async {
    final a = _account(message.accountId);
    if (a == null || !projects.containsKey(project)) {
      _reject(
        a == null ? MailFailure.configuration : MailFailure.projectUnavailable,
      );
      return null;
    }
    final generation = _generation[a.id];
    final rule = MailRule(
      id: _id(),
      name: message.subject,
      action: MailAction.investigate,
      accountId: a.id,
      project: project,
      skill: skill,
    );
    final incident = MailIncident(
      id: _id(),
      messageKeys: List.unmodifiable([message.key]),
      rule: rule,
      created: _now(),
      status: MailStatus.investigating,
    );
    final saved = await _commit((s) {
      if (_message(message.key) == null ||
          _changing.contains(a.id) ||
          generation != _generation[a.id] ||
          s.incidents.any(
            (i) =>
                i.messageKeys.contains(message.key) &&
                i.status == MailStatus.investigating,
          )) {
        return null;
      }
      return s.copyWith(incidents: [incident, ...s.incidents]);
    });
    if (!saved) return null;
    _error = null;
    final ready = Completer<MailIncident?>();
    final job = _enqueue(incident, generation, manual: message, ready: ready);
    unawaited(
      job.whenComplete(() {
        if (!ready.isCompleted) {
          final result = _incident(incident.id);
          ready.complete(result?.sessionId == null ? null : result);
        }
      }),
    );
    return ready.future;
  }

  Future<void> _enqueue(
    MailIncident i,
    int? generation, {
    _AutomaticWork? automatic,
    MailMessage? manual,
    Completer<MailIncident?>? ready,
  }) {
    _jobs = _jobs.then((_) async {
      final source = automatic?.source ?? manual;
      final alert = automatic?.alert;
      final rule = i.rule;
      bool current() {
        if (_disposed ||
            source == null ||
            _generation[source.accountId] != generation ||
            _changing.contains(source.accountId) ||
            _incident(i.id)?.status != MailStatus.investigating ||
            rule.project != null && !projects.containsKey(rule.project)) {
          return false;
        }
        // Local read/star edits and duplicate fetches may replace the object,
        // but a changed delivery must never inherit an earlier authorization.
        final stored = _message(source.key);
        if (stored == null ||
            stored.accountId != source.accountId ||
            stored.sender != source.sender ||
            stored.subject != source.subject ||
            stored.body != source.body ||
            !stored.received.isAtSameMomentAs(source.received) ||
            stored.verified != source.verified) {
          return false;
        }
        return automatic == null ||
            _account(source.accountId)?.enabled == true &&
                _rule(rule.id) == rule &&
                (source.verified || alert != null && alert.freshAt(_now()));
      }

      MailResult? result;
      MailFailure? failure;
      try {
        if (source != null && current()) {
          final skill = rule.skill;
          if (skill != null &&
              !(await skills(rule.project!)).containsKey(skill)) {
            failure = MailFailure.skillUnavailable;
          } else {
            if (current()) {
              // Only this invocation gets the verified view. Display names
              // and attachment names are outside the monitor's signature.
              final mail = alert == null
                  ? source
                  : MailMessage(
                      id: source.id,
                      accountId: source.accountId,
                      sender: source.sender,
                      subject: source.subject,
                      body: alert.body,
                      received: source.received,
                      verified: true,
                    );
              final runner = _investigator;
              if (manual != null && runner is LiveMailInvestigator) {
                result = await runner.investigate(
                  rule,
                  mail,
                  current,
                  onStarted: (sessionId) async {
                    final linked = _withStatus(
                      i,
                      MailStatus.investigating,
                      result: (finding: '', plan: '', sessionId: sessionId),
                    );
                    final saved = await _commit(
                      (s) => current() ? _replace(s, linked) : null,
                    );
                    if (!saved || !current()) {
                      throw const MailException(MailFailure.cancelled);
                    }
                    ready!.complete(linked);
                  },
                );
              } else {
                result = await runner.investigate(rule, mail, current);
              }
            }
          }
        }
      } on MailException catch (e) {
        failure = e.reason;
      } on Object {
        // Do not display a transport error containing mail or model inputs.
      }
      await _commit((s) {
        final incident = _incident(i.id);
        if (incident == null || incident.status != MailStatus.investigating) {
          return null;
        }
        final answer = result;
        final summary = rule.action == MailAction.summary;
        final ok =
            current() &&
            answer != null &&
            answer.finding.trim().isNotEmpty &&
            (summary ||
                answer.plan.trim().isNotEmpty &&
                    (answer.sessionId?.isNotEmpty ?? false));
        final status = !ok
            ? MailStatus.failed
            : summary
            ? MailStatus.summary
            : MailStatus.pending;
        return _replace(
          s,
          _withStatus(incident, status, result: ok ? answer : null),
        );
      });
      if (manual != null && failure != null && !_disposed) _reject(failure);
    });
    return _jobs;
  }

  MailIncident _withStatus(
    MailIncident i,
    MailStatus status, {
    List<String>? keys,
    MailResult? result,
  }) => MailIncident(
    id: i.id,
    messageKeys: keys == null ? i.messageKeys : List.unmodifiable(keys),
    rule: i.rule,
    created: i.created,
    status: status,
    finding: result?.finding ?? i.finding,
    plan: result?.plan ?? i.plan,
    sessionId: result?.sessionId ?? i.sessionId,
  );

  MailSnapshot _replace(MailSnapshot s, MailIncident next) => s.copyWith(
    incidents: [
      for (final item in s.incidents) item.id == next.id ? next : item,
    ],
  );

  Future<bool> _decide(String id, MailStatus status) => _commit((s) {
    final i = _incident(id);
    if (i == null ||
        i.plan.isEmpty ||
        (i.status != MailStatus.pending &&
            !(i.status == MailStatus.deferred &&
                status == MailStatus.confirmed))) {
      return null;
    }
    return _replace(s, _withStatus(i, status));
  });

  // Approval records a human decision. The investigator never gains write access.
  Future<bool> confirm(String incidentId) =>
      _decide(incidentId, MailStatus.confirmed);
  Future<bool> defer(String incidentId) =>
      _decide(incidentId, MailStatus.deferred);

  Future<bool> openSession(MailIncident incident) async {
    final item = _incident(incident.id);
    final path = item?.rule.project, id = item?.sessionId;
    if (_disposed ||
        path == null ||
        id == null ||
        !projects.containsKey(path)) {
      return false;
    }
    return _investigator.openSession(path, id);
  }

  @override
  void dispose() {
    _disposed = true;
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _gateway.dispose();
    super.dispose();
  }
}
