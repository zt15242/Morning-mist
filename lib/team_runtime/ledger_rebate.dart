part of 'ledger_identity.dart';

/// Distinct, synthetic, test-only registry. A v5 store or an R7b protocol
/// fixture cannot be opened under this profile. Authority checks are local.
abstract interface class OfflineRebateAuthority
    implements OfflineMessagesAuthority {
  String get rebateOwner;
  int get rebateEpoch;
}

enum RebateDecision { sources, plan, progressive, extraRound, accept, retire }

enum RebateBatch { trial, base, regeneration, rework, summary }

/// A read-only projection. All texts are local; only OfflineMessage.bytes may
/// cross the test socket. Reopening this view never schedules work.
final class RebatePosition {
  RebatePosition._(_RebateFlow f)
    : next = f.next,
      decision = f.decision,
      batch = f.batch,
      round = f.round,
      failedRetests = f.failedRetests,
      unchanged = f.unchanged,
      defects = List.unmodifiable(f.defects),
      blocked = f.blocked,
      regenerationOf = f.parent,
      pendingDelivery = f.pending,
      accepted = f.has(RebateDecision.accept),
      audit = jsonEncode(f.report),
      signature = jsonEncode(f.decisions[RebateDecision.accept.name]);
  final MessageTask? next;
  final RebateDecision? decision;
  final RebateBatch? batch;
  final int round, failedRetests, unchanged;
  final List<String> defects;
  final String? blocked, regenerationOf, pendingDelivery;
  final bool accepted;
  final String audit, signature;
}

// One projection from the protected request journal, never a separate mutable
// workflow database. The logical order is host-assigned, not lexical intent ID.
final class _RebateFlow {
  _RebateFlow(this.host, this.project, this.book, {String? except}) {
    _require(
      host._rebateEnabled && host.projects.containsKey(project),
      'Offline rebate profile required',
    );
    authority = host._registry as OfflineRebateAuthority;
    final db = host._projectDb(project);
    for (final row in db.select(
      "SELECT id,body FROM request_event WHERE kind='decision' ORDER BY seq",
    )) {
      final value = jsonDecode(row['body'] as String) as _Json;
      decisions[row['id'] as String] = value;
      if (value['baseline'] != _baseline ||
          value['owner'] != authority.rebateOwner ||
          value['epoch'] != authority.rebateEpoch ||
          value['projectDb'] != host.projects[project] ||
          !authority.authorizesBudget(_digest(value), authority.rebateOwner)) {
        blocked = 'staleDecision';
      }
    }
    final history =
        book.tickets.values
            .where((t) => t['project'] == project && t['intent'] != except)
            .toList()
          ..sort(
            (a, b) => (a['dispatch']['action'] as int).compareTo(
              b['dispatch']['action'] as int,
            ),
          );
    serial = history.length + 1;
    for (final t in history) {
      final p = book.position(t), id = t['intent'] as String;
      final event = host._response(t);
      final reply = event?['reply'] as _Json?;
      charges.add({
        'intent': id,
        'attempt': p.quote.attempt,
        'step': t['step'],
        'call': p._call,
        'batch': t['batch'],
        'parent': t['regeneration']?['parent'],
        'outcome': reply?['outcome'],
        'reason': reply?['rejection'],
        'kind': p.kind.name,
        'estimate': p.estimate?.toString(),
        'U0': p.quote.u0.toString(),
        'U1': p.u1?.toString(),
        'actual': p.actual?.toString(),
        'held': p.held.toString(),
        'version': p._lastEvent,
        'terminal': p.terminal,
        'unsent': p._unsent,
        'usage': reply?['usage'],
      });
      if (!book.countsAttempt(t)) continue;
      final task = MessageTask.values.byName(t['step'] as String);
      if (t['regeneration'] != null) {
        regenerated = true;
        parent = null;
      }
      if (event == null || reply == null) {
        blocked = 'unverified';
        continue;
      }
      // A later dispute or revocation blocks new use. It must not remove an
      // already sealed artifact from the historical chain used by reviews.
      if (!host._usable(t, book, event) ||
          !p.terminal ||
          p.estimate == null ||
          reply['model'] != LiveProposalCodec.model ||
          reply['tier'] != 'standard' ||
          t['dispatch']['ownerEpoch'] != authority.rebateEpoch ||
          t['rebate']['baseline'] != _baseline ||
          reply['stale'] == true) {
        blocked = 'unverified';
        if (host._request(project, 'delivered', id) == null) continue;
      }
      if (reply['outcome'] != 'accepted') {
        final reason = reply['rejection'] as String?;
        if (reason != null && reason.startsWith('missing:')) {
          final key = '${task.name}:$reason';
          missing[key] = (missing[key] ?? 0) + 1;
          if (missing[key]! >= 2) blocked = 'missingEvidence';
        }
        if (task == MessageTask.plan ||
            regenerated ||
            !const {'format', 'truncated'}.contains(reply['outcome'])) {
          blocked ??= reason ?? reply['outcome'] as String;
        } else {
          parent = id;
        }
        continue;
      }
      final delivered = host._request(project, 'delivered', id);
      if (delivered == null) {
        pending = id;
        continue;
      }
      final proposal = reply['proposal'] as _Json;
      final codec = contract(task);
      codec.validate(proposal);
      final artifact = _artifact(t, event, delivered['ref'] as String);
      _require(
        _digest(delivered) == _digest(artifact),
        'Changed rebate artifact',
      );
      if (task == MessageTask.candidate && candidate != null) {
        unchanged =
            _substance(candidate!['body'] as _Json) == _substance(proposal)
            ? unchanged + 1
            : 0;
        if (unchanged >= 2) blocked = 'noChange';
      }
      if (task == MessageTask.review) {
        defects = codec.issues(proposal);
        if (defects.isNotEmpty && round > 0) {
          failedRetests++;
          if (round >= 3) {
            blocked = 'lastRoundFailed';
          } else if (failedRetests >= 2 && !has(RebateDecision.extraRound)) {
            blocked = 'failedRetests';
          }
        }
        reviews.add({
          'submission': id,
          'candidate': candidate!['digest'],
          'seal': seal!['digest'],
          'failedRetest': round > 0 && defects.isNotEmpty,
          'defects': defects,
        });
      }
      artifacts[task] = {...artifact, 'body': proposal};
      if (task == MessageTask.plan) trialTicket = t;
      if (task == MessageTask.candidate) {
        round = t['rebate']['round'] as int;
        final original = book.tickets[t['regeneration']?['parent']] ?? t;
        revisionPackage = original['grants'][2] as String;
      }
    }
    if (has(RebateDecision.retire)) blocked = 'retired';
    if (has(RebateDecision.plan) && !planVerified) blocked = 'planUnverified';
    if (host._outbox().isNotEmpty) blocked = 'pendingPosting';
  }
  final OfflineLedger host;
  final String project;
  final _BudgetBook book;
  late final OfflineRebateAuthority authority;
  final decisions = <String, _Json>{};
  final artifacts = <MessageTask, _Json>{};
  final charges = <_Json>[], reviews = <_Json>[];
  final missing = <String, int>{};
  List<String> defects = [];
  int round = 0, failedRetests = 0, unchanged = 0;
  late final int serial;
  String? parent, pending, blocked, revisionPackage;
  bool regenerated = false;
  _Json? trialTicket;
  _Json? get seal => artifacts[MessageTask.expectation];
  _Json? get candidate => artifacts[MessageTask.candidate];
  _Json? get review => artifacts[MessageTask.review];
  bool has(RebateDecision d) => decisions.containsKey(d.name);
  bool get planVerified =>
      trialTicket != null &&
      trialTicket!['dispatch']['boot'] != host.bootId &&
      authority.approvedPlan(
        artifacts[MessageTask.plan]!['evidence'] as String,
      );
  _RebateContract contract(MessageTask task) =>
      _RebateContract(task, seal, candidate, review, defects);
  String _substance(_Json body) => _digest([
    for (final k in _mappingFields.keys) body['mapping'][k],
    body['changes'],
    for (final key in _specs.keys)
      [
        body['actual'][key]['result'],
        body['actual'][key]['excessMinor'],
        for (final k in ['netMinor', 'baseMinor', 'hundredths'])
          body['actual'][key]['derivation'][k],
      ],
  ]);
  _Json _artifact(_Json t, _Json event, String ref) {
    final fields = {
      'ref': ref,
      'ticket': _digest(t),
      'evidence': _digest(event),
      'proposal': _digest(event['reply']['proposal'] as Map),
      'author': t['rebate']['author'],
      'baseline': _baseline,
      'dependencies': t['binding'],
      'round': t['rebate']['round'],
      'step': t['step'],
      'epoch': t['dispatch']['ownerEpoch'],
      'call': event['data']['call'],
    };
    return {...fields, 'digest': _digest(fields)};
  }

  RebateDecision? get decision {
    if (has(RebateDecision.accept) || pending != null) return null;
    if (blocked == 'failedRetests' && !has(RebateDecision.extraRound)) {
      return RebateDecision.extraRound;
    }
    if (blocked != null) return null;
    if (!has(RebateDecision.sources)) return RebateDecision.sources;
    if (trialTicket != null && !has(RebateDecision.plan)) {
      return RebateDecision.plan;
    }
    if (artifacts.containsKey(MessageTask.requirements) &&
        !has(RebateDecision.progressive)) {
      return RebateDecision.progressive;
    }
    if (artifacts.containsKey(MessageTask.summary)) {
      return RebateDecision.accept;
    }
    return null;
  }

  MessageTask? get next {
    if (decision != null ||
        pending != null ||
        blocked != null ||
        has(RebateDecision.accept)) {
      return null;
    }
    if (trialTicket == null) return MessageTask.plan;
    if (!has(RebateDecision.progressive)) return MessageTask.requirements;
    if (seal == null) return MessageTask.expectation;
    if (candidate == null) return MessageTask.candidate;
    if (review == null || review!['round'] != round) return MessageTask.review;
    return defects.isEmpty ? MessageTask.summary : MessageTask.candidate;
  }

  int get targetRound =>
      next == MessageTask.candidate && candidate != null ? round + 1 : round;
  RebateBatch? get batch {
    final task = next;
    if (task == null) return null;
    if (parent != null) return RebateBatch.regeneration;
    if (task == MessageTask.plan) return RebateBatch.trial;
    if (task == MessageTask.summary) return RebateBatch.summary;
    if (targetRound > 0) return RebateBatch.rework;
    return RebateBatch.base;
  }

  _Json get dependencies => {
    'projectDb': host.projects[project],
    'baseline': _baseline,
    'epoch': authority.rebateEpoch,
    for (final e in decisions.entries) e.key: _digest(e.value),
    'artifacts': {
      for (final e in artifacts.entries) e.key.name: e.value['digest'],
    },
    'round': targetRound,
    'defects': defects,
  };
  _Json get binding => {
    ...dependencies,
    'task': next!.name,
    'author': _digest([
      host.projects[project],
      next!.role,
      authority.rebateEpoch,
    ]),
  };
  _Json get report => {
    'dependencies': dependencies,
    'D-02': '跨季退款未决',
    'scope': _coverage,
    'unverified': '审批及权限执行未验，未联调，无发布授权。仅签收方案和六组固定样例。',
    'checks': {
      for (final e in _criteria.entries)
        e.key: {
          'criterion': e.value,
          'required': e.key == 'AC-04' || e.key == 'AC-05'
              ? 'independentDesign'
              : 'sealedIntegerComparison',
          'evidence': review?['digest'],
          'passed':
              review != null &&
              review!['round'] == round &&
              !defects.any((d) => d.startsWith(e.key)),
        },
    },
    'reviews': reviews,
    'missing': missing,
    'unchanged': unchanged,
    'failedRetests': failedRetests,
    'blocked': blocked,
    'currency': authority.budgetCurrency,
    'charges': charges,
    'estimatesAreNotDebits': true,
    'statements': book.statements.isEmpty
        ? 'unbilled'
        : {
            for (final e in book.statements.entries)
              e.key: [e.value.status.name, e.value.version],
          },
    'artifacts': {for (final e in artifacts.entries) e.key.name: e.value},
  };
}

extension LedgerRebate on OfflineLedger {
  bool get _rebateEnabled => _registry is OfflineRebateAuthority;
  _RebateFlow _flow(String project, {_BudgetBook? book, String? except}) =>
      _RebateFlow(
        this,
        project,
        book ?? _book(_month(_checkedNow())),
        except: except,
      );
  RebatePosition rebatePosition(String project) =>
      _exclusive(() => RebatePosition._(_flow(project)));

  BudgetApproval proposeRebateDecision(
    String project,
    RebateDecision decision, {
    required String reason,
  }) => _exclusive(() {
    final now = _observeBudget();
    final f = _flow(project);
    _names([reason]);
    _require(
      f.authority.rebateEpoch > 0 &&
          (decision == f.decision ||
              (decision == RebateDecision.retire &&
                  !f.has(RebateDecision.accept) &&
                  !f.has(decision))) &&
          (decision != RebateDecision.plan || f.planVerified),
      'Unavailable rebate decision',
    );
    return BudgetApproval._({
      ..._header(_id(), f.authority.rebateOwner, _month(now)),
      'kind': 'rebateDecision',
      'project': project,
      'projectDb': projects[project],
      'epoch': f.authority.rebateEpoch,
      'boot': bootId,
      'decision': decision.name,
      'reason': reason,
      'at': now.microsecondsSinceEpoch,
      'baseline': _baseline,
      'dependencies': f.dependencies,
      if (decision == RebateDecision.sources) ...{
        'sources': _sources,
        'samples': _specs,
        'version': 1,
      },
      if (decision == RebateDecision.progressive) ...{
        'D-01': '分段累进',
        'D-02': '跨季退款未决',
      },
      if (decision == RebateDecision.accept) 'delivery': f.report,
    });
  });
  bool applyRebateDecision(BudgetApproval approval) => _exclusive(() {
    final d = approval._data;
    _require(
      _rebateEnabled &&
          d['kind'] == 'rebateDecision' &&
          d['identity'] == _billingIdentity,
      'Foreign rebate decision',
    );
    final project = d['project'] as String;
    final decision = RebateDecision.values.byName(d['decision'] as String);
    final prior = _request(project, 'decision', decision.name);
    if (prior != null) {
      _require(_digest(prior) == approval.digest, 'Changed decision');
      return false;
    }
    _observeBudget();
    _dispatchWrite(_projectDb(project), null, () {
      _approve(approval);
      final f = _flow(project);
      _require(
        d['boot'] == bootId &&
            d['epoch'] == f.authority.rebateEpoch &&
            approval.owner == f.authority.rebateOwner &&
            (decision == RebateDecision.retire || decision == f.decision) &&
            (decision != RebateDecision.plan || f.planVerified) &&
            _digest(f.dependencies) == _digest(d['dependencies'] as Map) &&
            (decision != RebateDecision.accept ||
                _digest(f.report) == _digest(d['delivery'] as Map)),
        'Stale decision',
      );
      _projectEvent(project, 'decision', decision.name, d);
    }, message: MessageStep.decision);
    return true;
  });

  /// Only a named, bounded subset may be funded. Its approval is not a send.
  BudgetApproval proposeRebateBatch(
    String project, {
    required String batch,
    required BigInt limit,
    required BigInt perStep,
    required DateTime expires,
    required String reason,
    String? trial,
  }) {
    final f = _exclusive(() => _flow(project));
    final type = f.batch;
    _require(
      type != null &&
          (type == RebateBatch.trial) == (trial != null) &&
          perStep > BigInt.zero &&
          perStep <= limit,
      'Unavailable rebate batch',
    );
    _names([?trial]);
    final steps = switch (type!) {
      RebateBatch.base => MessageTask.values.skip(f.next!.index),
      RebateBatch.rework => [
        if (f.next == MessageTask.candidate) MessageTask.candidate,
        MessageTask.review,
      ],
      _ => [f.next!],
    };
    final approval = proposeLimit(
      command: _id(),
      owner: f.authority.rebateOwner,
      reason: reason,
      limit: limit,
      project: project,
      batch: batch,
      steps: {for (final s in steps) s.name},
      attempts: steps.length,
      expires: expires,
      regenerationOf: f.parent,
    );
    return BudgetApproval._({
      ...approval._data,
      'rebate': {
        'type': type.name,
        'perStep': perStep.toString(),
        'trial': trial,
        'manual': true,
        'dependencies': f.dependencies,
        'at': _checkedNow().microsecondsSinceEpoch,
      },
    });
  }

  OfflineMessage previewRebate(String project) => _exclusive(() {
    final f = _flow(project);
    _require(f.next != null, 'No rebate step');
    return OfflineMessage._(
      this,
      f.next!,
      _messages.receiver,
      f.contract(f.next!),
    );
  });

  BudgetPreview previewRebateSend(
    TeamQuote quote, {
    required String batch,
    required DateTime expires,
  }) {
    final f = _exclusive(() => _flow(quote.project));
    final grant =
        f.book.limits[_scope(quote.project, batch, f.book.month)]?['rebate']
            as _Json?;
    _require(grant != null && f.next != null, 'No approved rebate batch');
    final digest = _digest(f.binding);
    return previewBudget(
      quote,
      command: _id(),
      intent: _id(),
      batch: batch,
      step: f.next!.name,
      workspace: 'offline-rebate',
      permit: _id(),
      bindingDigest: digest,
      owner: f.authority.rebateOwner,
      cap: _money(grant!['perStep']),
      expires: expires,
      dispatch: DispatchGrant(
        member: f.next!.role,
        ownerEpoch: f.authority.rebateEpoch,
        action: f.serial,
        version: quote._data['revision'] as int,
        dependencies: digest,
        trial: grant['trial'] as String?,
      ),
    );
  }

  bool _allowsRebate(_Json t, _BudgetBook book, bool preparing) {
    final project = t['project'] as String;
    final f = _flow(
      project,
      book: book,
      except: preparing ? t['intent'] as String : null,
    );
    final limit =
        book.limits[_scope(project, t['batch'] as String, book.month)];
    final batch = limit?['rebate'] as _Json?;
    final grant = t['dispatch'] as _Json;
    final trial = f.trialTicket;
    if (batch == null ||
        f.next?.name != t['step'] ||
        batch['manual'] != true ||
        batch['trial'] != grant['trial'] ||
        t['owner'] != f.authority.rebateOwner ||
        t['cap'] != batch['perStep'] ||
        grant['action'] != f.serial ||
        grant['ownerEpoch'] != f.authority.rebateEpoch ||
        grant['version'] != t['quote']['revision'] ||
        grant['dependencies'] != _digest(f.binding) ||
        t['binding'] != _digest(f.binding) ||
        _digest(t['rebate'] as Map) != _digest(f.binding) ||
        t['regeneration']?['parent'] != f.parent ||
        (trial != null &&
            (trial['quote']['route'] != t['quote']['route'] ||
                trial['quote']['basis']['domain'] !=
                    t['quote']['basis']['domain'] ||
                trial['quote']['revision'] != t['quote']['revision'] ||
                trial['quote']['basisId'] != t['quote']['basisId']))) {
      return false;
    }
    final deps = batch['dependencies'] as _Json;
    if (deps['epoch'] != f.authority.rebateEpoch ||
        deps['baseline'] != _baseline ||
        deps['projectDb'] != projects[project]) {
      return false;
    }
    if (f.batch == RebateBatch.summary && batch['type'] == 'base') return true;
    if (batch['type'] != f.batch?.name) return false;
    if (f.batch == RebateBatch.base) return true;
    if (f.batch == RebateBatch.rework && f.next == MessageTask.review) {
      return (f.revisionPackage == _digest(limit!) ||
              deps['artifacts']['candidate'] == f.candidate!['digest']) &&
          deps['round'] == f.round &&
          deps['artifacts']['review'] == f.review!['digest'] &&
          deps['artifacts']['expectation'] == f.seal!['digest'];
    }
    if (_digest(deps) != _digest(f.dependencies)) return false;
    if (f.parent != null) {
      final parent = book.tickets[f.parent]!;
      return t['regeneration']['failure'] == _digest(_response(parent)!) &&
          t['regeneration']['ledgerVersion'] ==
              book.position(parent)._lastEvent &&
          parent['quote']['wire'] == t['quote']['wire'] &&
          parent['binding'] == t['binding'];
    }
    return true;
  }

  bool _deliverRebate(_Json t, _Json event) {
    final project = t['project'] as String, id = t['intent'] as String;
    final f = _flow(project, except: id);
    if (f.next?.name != t['step'] ||
        _digest(f.binding) != t['binding'] ||
        event['reply']['stale'] == true ||
        !_messages.currentDependencies(_digest(t))) {
      return false;
    }
    final task = f.next!;
    f.contract(task).validate(event['reply']['proposal'] as _Json);
    final artifact = f._artifact(t, event, _id().substring(0, 12));
    _dispatchWrite(_projectDb(project), null, () {
      _projectEvent(project, 'delivered', id, artifact);
    }, message: MessageStep.delivery);
    return true;
  }
}
