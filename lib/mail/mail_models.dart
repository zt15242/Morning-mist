import 'mail_alert_signature.dart';

enum MailProvider { microsoft, qq, tencent }

class MailFolder {
  const MailFolder({
    required this.id,
    required this.name,
    this.inbox = false,
    this.incoming = true,
    this.cursor,
    this.ready = false,
  });
  static const primary = MailFolder(id: 'inbox', name: 'Inbox', inbox: true);
  final String id, name;
  final bool inbox, incoming, ready;
  final String? cursor;

  MailFolder withSync(String? cursor, bool ready) => MailFolder(
    id: id,
    name: name,
    inbox: inbox,
    incoming: incoming,
    cursor: cursor,
    ready: ready,
  );
}

abstract interface class MailFolderGateway implements MailGateway {
  Future<List<MailFolder>> listFolders(MailAccount account);
  @override
  Future<MailPage> sync(MailAccount account, {String folderId = 'inbox'});
}

class MailAccount {
  const MailAccount({
    required this.id,
    required this.provider,
    required this.email,
    this.clientId = '',
    this.days = 30,
    this.intervalMinutes = 5,
    this.enabled = true,
    this.cursor,
    this.lastSync,
    this.folders = const [MailFolder.primary],
  });
  final List<MailFolder> folders;
  final String id, email, clientId;
  final MailProvider provider;
  final int days, intervalMinutes;
  final bool enabled;
  final String? cursor;
  final DateTime? lastSync;

  MailAccount copyWith({
    int? days,
    int? intervalMinutes,
    bool? enabled,
    String? cursor,
    DateTime? lastSync,
    bool reset = false,
    List<MailFolder>? folders,
  }) => MailAccount(
    id: id,
    provider: provider,
    email: email,
    clientId: clientId,
    days: days ?? this.days,
    intervalMinutes: intervalMinutes ?? this.intervalMinutes,
    enabled: enabled ?? this.enabled,
    cursor: reset ? null : cursor ?? this.cursor,
    lastSync: reset ? null : lastSync ?? this.lastSync,
    folders:
        folders ??
        (reset
            ? [for (final f in this.folders) f.withSync(null, false)]
            : this.folders),
  );
}

class MailMessage {
  const MailMessage({
    required this.id,
    required this.accountId,
    required this.sender,
    required this.subject,
    required this.body,
    required this.received,
    this.name = '',
    this.unread = true,
    this.starred = false,
    this.verified = false,
    this.attachments = const [],
    this.folderId = 'inbox',
  });
  final String folderId;
  final String id, accountId, sender, name, subject, body;
  final DateTime received;
  final bool unread, starred, verified;
  final List<String> attachments;
  String get key => folderId == 'inbox'
      ? '$accountId:$id'
      : '$accountId:folder:${folderId.length}:$folderId:$id';

  MailMessage copyWith({bool? unread, bool? starred, String? folderId}) =>
      MailMessage(
        folderId: folderId ?? this.folderId,
        id: id,
        accountId: accountId,
        sender: sender,
        name: name,
        subject: subject,
        body: body,
        received: received,
        verified: verified,
        attachments: attachments,
        unread: unread ?? this.unread,
        starred: starred ?? this.starred,
      );
}

/// A page and its opaque resume point are committed together. A reset is a
/// new baseline (for example after UIDVALIDITY changes), never a live alert.
class MailPage {
  const MailPage({
    required this.messages,
    required this.cursor,
    this.removedIds = const [],
    this.more = false,
    this.reset = false,
    this.progress,
  });
  // Counts for this page and the remaining server queue, including messages
  // checked but outside the exact date range. Delta feeds may omit counts.
  final ({int processed, int remaining})? progress;
  final List<MailMessage> messages;
  final List<String> removedIds;
  final String cursor;
  final bool more, reset;
}

enum MailFailure {
  credentials,
  network,
  configuration,
  projectUnavailable,
  skillUnavailable,
  storage,
  vault,
  cache,
  model,
  invalidResponse,
  cancelled,
}

class MailException implements Exception {
  const MailException(this.reason);
  final MailFailure reason;
}

abstract interface class MailGateway {
  Future<MailAccount> connect({
    required MailProvider provider,
    required String email,
    required String credential,
    required String clientId,
  });
  Future<MailPage> sync(MailAccount account);
  Future<void> disconnect(MailAccount account);
  void dispose();
}

enum MailAction { investigate, summary, notify }

class MailRule {
  const MailRule({
    required this.id,
    required this.name,
    required this.action,
    this.accountId,
    this.sender = '',
    this.subject = '',
    this.body = '',
    this.exclude = '',
    this.verificationKey = '',
    this.project,
    this.skill,
    this.mergeMinutes = 30,
    this.dailyLimit = 5,
    this.enabled = false,
  });
  final String id, name, sender, subject, body, exclude, verificationKey;
  final String? accountId, project, skill;
  final MailAction action;
  final int mergeMinutes, dailyLimit;
  final bool enabled;

  bool matches(MailMessage m) => _matches(m, m.body);

  bool _matches(MailMessage m, String text) {
    bool includes(String s, String term) =>
        s.toLowerCase().contains(term.trim().toLowerCase());
    return (accountId == null || m.accountId == accountId) &&
        (sender.trim().isEmpty ||
            m.sender.trim().toLowerCase() == sender.trim().toLowerCase()) &&
        includes(m.subject, subject) &&
        includes(text, body) &&
        (exclude.trim().isEmpty || !includes(m.subject, exclude));
  }

  /// Trial matching checks authenticity at receipt, not whether the event
  /// has already been processed or is still recent enough to run now.
  bool accepts(MailMessage m, String recipient) =>
      m.verified ? matches(m) : signedAlert(m, recipient) != null;

  MailAlertSignature? signedAlert(MailMessage m, String recipient) {
    if (verificationKey.isEmpty || !matches(m)) return null;
    final alert = MailAlertSignature.verify(
      key: verificationKey,
      recipient: recipient,
      sender: m.sender,
      subject: m.subject,
      body: m.body,
      received: m.received,
    );
    // An event ID or a line of signature metadata cannot satisfy a body filter.
    return alert != null && _matches(m, alert.body) ? alert : null;
  }
}

enum MailStatus {
  notified,
  investigating,
  pending,
  confirmed,
  deferred,
  failed,
  summary,
  recovered,
}

class MailIncident {
  const MailIncident({
    required this.id,
    required this.messageKeys,
    required this.rule,
    required this.created,
    required this.status,
    this.finding = '',
    this.plan = '',
    this.sessionId,
  });
  final String id;
  final List<String> messageKeys;
  final MailRule rule;
  final DateTime created;
  final MailStatus status;
  final String finding, plan;
  final String? sessionId;
}

// Keep every run in history. Only the newest proposal for the same single
// delivery and investigation scope needs a decision.
Iterable<MailIncident> pendingProposals(List<MailIncident> incidents) sync* {
  final seen = <(String, String?, String?)>{};
  final ordered = [...incidents]
    ..sort((a, b) => b.created.compareTo(a.created));
  for (final item in ordered) {
    if (item.status != MailStatus.pending &&
        item.status != MailStatus.confirmed &&
        item.status != MailStatus.deferred) {
      continue;
    }
    if (item.messageKeys.length == 1 &&
        !seen.add((
          item.messageKeys.single,
          item.rule.project,
          item.rule.skill,
        ))) {
      continue;
    }
    if (item.status == MailStatus.pending) yield item;
  }
}

abstract interface class LiveMailInvestigator implements MailInvestigator {
  @override
  Future<MailResult> investigate(
    MailRule rule,
    MailMessage mail,
    bool Function() current, {
    Future<void> Function(String id)? onStarted,
  });
}

/// A read-only run returns a proposal, never a command or an implementation.
typedef MailResult = ({String finding, String plan, String? sessionId});

abstract interface class MailInvestigator {
  Map<String, String> get projects;
  Future<Map<String, String>> skills(String path);
  Future<MailResult> investigate(
    MailRule rule,
    MailMessage mail,
    bool Function() current,
  );
  Future<bool> openSession(String project, String sessionId);
}
