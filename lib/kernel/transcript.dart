import 'dart:math' as math;

import '../chat/chat_models.dart';
import '../chat/team_chat_turn.dart';
import '../swarm/swarm_model.dart';
import 'kernel_event.dart';
import 'kernel_types.dart';

/// Local copy of a kernel's conversation, changed only by applying its
/// events. Idempotent: an event at or below [lastSeq] is ignored, items are
/// replaced by id and deltas land at their offset, so replaying events
/// leaves it as it was.
///
/// [liveItems] holds what was reported. [itemAt] applies the team chat
/// presentation; that never changes an event or an outcome.
class Transcript {
  Transcript({
    int historyCount = 0,
    this.history,
    List<FileChange> changes = const [],
    this.usage,
    this.queuedInPlace = false,
  }) : _historyCount = history == null ? 0 : historyCount,
       edits = [
         for (final change in changes) (seq: 0, change: change, turnId: null),
       ];

  /// Leading items of an earlier conversation, built on demand (it may be
  /// huge). Their ids are their indexes.
  final ChatItem Function(int index)? history;
  int _historyCount;

  final List<String> _ids = [];
  final List<ChatItem> _items = [];
  final Map<String, int> _indexOf = {};
  final Set<String> _streaming = {};

  /// Messages sent while the agent works, waiting their turn: not in the
  /// conversation until taken up, where they go after all before them.
  /// Unless [queuedInPlace].
  final Map<String, UserMessageItem> _queued = {};

  /// Whether a message sent while the agent works is in the conversation
  /// at once, where it was sent (as a chat app has it), and stays there
  /// when taken up: not apart until then.
  final bool queuedInPlace;

  /// Highest event sequence applied.
  int lastSeq = 0;

  /// Bumped on every change, to cache projections.
  int version = 0;

  /// How many items were put before the others ([HistoryPrepended]) in all:
  /// what the indexes of those there were moved by.
  int prepended = 0;

  String? activeTurn;

  /// When the turn under way began, as it was told.
  DateTime? turnStartedAt;

  /// What the agent is busy with out of sight, while a turn runs.
  KernelActivity? activity;

  /// What the model has written in the turn under way, and how fast.
  TurnOutput? output;
  final Set<String> _endedTurns = {};

  /// The last live turn's own final prose, captured before a queued or
  /// background turn can append to the transcript. Null text is not success.
  ({String id, String? text})? lastOutcome;

  // Granted only by the sender on a matching live start, never on replay.
  String? _teamTurn;
  bool lastTeamTurnCancelled = false;

  /// A stop can race a successful response from the provider.
  void cancelTeamTurn() {
    if (_teamTurn != null && activeTurn == _teamTurn) {
      lastTeamTurnCancelled = true;
    }
  }

  // Only chats with a projection need a separate display order. A local answer
  // is anchored to its prompt (so it rewinds with it), not a kernel item.
  List<(String, ChatItem?)>? _view;
  final _reviewPrompts = <String>{};
  final _teamText = <String, String?>{};
  TeamChatTurn? _employee;
  String? get employeeStatus => _employee?.working;

  bool _hidden(String id) => _teamText.containsKey(id) && _teamText[id] == null;

  void _restoreView(ChatItem item) {
    if (item case UserMessageItem(recordedTeam: final view?)) {
      _displayOrder();
      for (final entry in view.entries) {
        if (!_indexOf.containsKey(entry.key)) {
          _teamText[entry.key] = entry.value;
        }
      }
    }
  }

  List<(String, ChatItem?)> _displayOrder() =>
      _view ??= [for (final id in _ids) (id, null)];

  // View-only: the question and answer rewind with the last real item,
  // without creating a send, changing a turn outcome or exposing a prompt
  // that can grant authority, be forked, or serve as a later requirement.
  void showLocalStatus(String question, String reply) {
    if (_ids.isEmpty) return;
    final anchor = _ids.last;
    _displayOrder()
      ..add((anchor, UserMessageItem(text: question, sentAt: DateTime.now())))
      ..add((anchor, AssistantTextItem(reply, finalReply: true)));
    version++;
  }

  /// Remove the host-consumed plan from the live view without consuming the
  /// right to show a local failure summary if no review can start.
  bool hideTeamDrafts(String turnId) {
    final prompt = _indexOf[turnId];
    if (_teamTurn != turnId ||
        lastOutcome?.id != turnId ||
        lastTeamTurnCancelled ||
        activeTurn != null ||
        hasStreamingItem ||
        _pending.isNotEmpty ||
        _queued.isNotEmpty ||
        prompt == null ||
        turnMessage(turnId)?.queued != false) {
      return false;
    }
    for (var i = prompt + 1; i < _items.length; i++) {
      if (_items[i] is UserMessageItem) return false;
    }
    final view = _displayOrder();
    // The planning turn may be the only turn available for a local summary.
    view.removeWhere((row) {
      final i = _indexOf[row.$1]!;
      return row.$2 == null && i > prompt && _items[i] is AssistantTextItem;
    });
    version++;
    return true;
  }

  /// Replace this turn's drafts in the view, or supply an answer even if
  /// the model returned none. No sequence, usage or completion is invented.
  bool presentTeamReply(String turnId, String text) {
    if (text.trim().isEmpty || !hideTeamDrafts(turnId)) return false;
    _displayOrder().add((turnId, AssistantTextItem(text, finalReply: true)));
    _teamTurn = null;
    return true;
  }

  String? _finalText(int start) {
    final texts = <String>[];
    for (var i = start; i < _items.length; i++) {
      switch (_items[i]) {
        case UserMessageItem() when _teamTurn != null && _ids[i] != _teamTurn:
          return null;
        case NoticeItem(kind: NoticeKind.error):
          return null;
        case AssistantTextItem(finalReply: true, :final text):
          if (text.trim().isNotEmpty) texts.add(text.trim());
        default:
          break;
      }
    }
    return texts.isEmpty ? null : texts.join('\n\n');
  }

  /// Sequence of the last turn end; 0 before any.
  int lastTurnEndSeq = 0;

  /// Whether the last turn to end was stopped rather than done.
  bool lastTurnInterrupted = false;

  /// Whether the last turn to end was one the agent took up on its own
  /// (see [TurnStarted.unprompted]).
  bool lastTurnUnprompted = false;
  bool _activeUnprompted = false;
  String? _activeContinuesTurnId;
  int? _activeTurnStart;

  /// Whether the turn under way is one the agent took up on its own.
  bool get activeTurnUnprompted => activeTurn != null && _activeUnprompted;

  final Map<String, InteractionRequest> _pending = {};

  /// Every file change reported, with its sequence and turn, oldest
  /// first.
  final List<({int seq, FileChange change, String? turnId})> edits;

  /// Changes at or below this sequence were reverted.
  int revertedSeq = -1;

  /// The plan the agent last wrote, and the sequence it was reported at
  /// (higher with each writing).
  ({String path, int seq})? plan;

  ContextUsage? usage;
  UsageStats? stats;
  List<KernelTask> tasks = const [];

  /// The session's goal, if it has one (or just met one).
  KernelGoal? goal;

  /// The session's Antigravity native swarm, if one is active or kept.
  SwarmSnapshot? swarm;

  /// Sequence of the first swarm report, to auto-open the Swarm panel once.
  int swarmSeq = 0;

  int get length => _historyCount + (_view?.length ?? _items.length);

  ChatItem itemAt(int index) {
    if (index < _historyCount) return history!(index);
    final at = index - _historyCount;
    final view = _view;
    if (view == null) return _items[at];
    final (id, local) = view[at];
    if (local != null) return local;
    final item = _items[_indexOf[id]!];
    final text = _teamText[id];
    if (item is AssistantTextItem && text != null) {
      return item.copyWith(raw: text, finalReply: true);
    }
    if (item is UserMessageItem &&
        (text != null || _reviewPrompts.contains(id))) {
      return UserMessageItem(
        text: text ?? 'M01',
        fromAgent: 'M01',
        fromSession: text == null ? null : item.fromSession,
        sentAt: item.sentAt,
        finishedAt: item.finishedAt,
        worked: item.worked,
        usage: item.usage,
        stopped: item.stopped,
      );
    }
    return item;
  }

  bool get hasStreamingItem => _streaming.isNotEmpty;

  /// Whether the item at [index] is still coming in.
  bool isStreamingAt(int index) => _streaming.contains(idAt(index));

  InteractionRequest? get pendingInteraction =>
      _pending.isEmpty ? null : _pending.values.first;

  /// The messages waiting their turn (see [UserMessageItem.queued]), with
  /// their ids, the next first.
  List<(String, UserMessageItem)> get queued => [
    for (final MapEntry(:key, :value) in _queued.entries) (key, value),
  ];

  /// Puts the queued messages in the order [ids] gives; returns whether
  /// that changed it.
  bool _reorderQueued(List<String> ids) {
    final order = <String, UserMessageItem>{
      for (final id in ids) id: ?_queued[id],
    };
    // Those not named keep their places after them.
    for (final MapEntry(:key, :value) in _queued.entries) {
      order.putIfAbsent(key, () => value);
    }
    if (_sameOrder(order.keys, _queued.keys)) return false;
    _queued
      ..clear()
      ..addAll(order);
    return true;
  }

  static bool _sameOrder(Iterable<String> a, Iterable<String> b) {
    final left = a.iterator;
    final right = b.iterator;
    while (true) {
      final hasLeft = left.moveNext();
      if (hasLeft != right.moveNext()) return false;
      if (!hasLeft) return true;
      if (left.current != right.current) return false;
    }
  }

  /// The items of this session (not the earlier history), with their ids.
  Iterable<(String, ChatItem)> get liveItems sync* {
    for (var i = 0; i < _items.length; i++) {
      yield (_ids[i], _items[i]);
    }
  }

  /// Applies [event]; returns whether anything changed.
  bool apply(
    KernelEvent event, {
    bool teamOnly = false,
    bool teamReview = false,
    TeamChatTurn? employee,
  }) {
    if (event.seq <= lastSeq) return false;
    lastSeq = event.seq;
    switch (event) {
      case TurnStarted(
        :final turnId,
        :final unprompted,
        :final continuesTurnId,
      ):
        if (activeTurn == turnId || _endedTurns.contains(turnId)) return false;
        _teamTurn =
            teamOnly &&
                !unprompted &&
                continuesTurnId == null &&
                !_indexOf.containsKey(turnId)
            ? turnId
            : null;
        lastTeamTurnCancelled = false;
        _employee = _teamTurn == null ? null : employee;
        if (_employee case final work?) {
          _displayOrder();
          _teamText[turnId] = work.prompt;
        }
        if (_teamTurn != null && teamReview) {
          _reviewPrompts.add(turnId);
          _displayOrder();
        }
        activeTurn = turnId;
        turnStartedAt = DateTime.now();
        _activeUnprompted = unprompted;
        _activeContinuesTurnId = continuesTurnId;
        _activeTurnStart = _items.length;
        output = null;
        if (continuesTurnId != null) {
          _clearFinalReplies(continuesTurnId);
        }
      case TurnEnded(
        :final turnId,
        :final interrupted,
        :final failed,
        :final worked,
        :final usage,
        :final finishedAt,
      ):
        // An unrelated completion must not settle this turn's streams or
        // consume its pending interactions.
        if (activeTurn != null && activeTurn != turnId) return false;
        if (!_endedTurns.add(turnId)) return false;
        final unprompted = activeTurn == turnId && _activeUnprompted;
        final continuesTurnId = activeTurn == turnId
            ? _activeContinuesTurnId
            : null;
        final turnStart = activeTurn == turnId ? _activeTurnStart : null;
        lastTurnUnprompted = unprompted;
        if (activeTurn == turnId) {
          activeTurn = null;
          turnStartedAt = null;
          _activeContinuesTurnId = null;
          _activeTurnStart = null;
        }
        activity = null;
        output = null;
        lastTurnEndSeq = event.seq;
        if (_teamTurn == turnId && interrupted && !failed) {
          lastTeamTurnCancelled = true;
        }
        lastTurnInterrupted = interrupted || failed || lastTeamTurnCancelled;
        final unanswered =
            _pending.isNotEmpty ||
            _teamTurn == turnId &&
                (turnMessage(turnId)?.queued != false ||
                    _streaming.any((id) {
                      final index = _indexOf[id];
                      return index != null &&
                          _items[index] is AssistantTextItem;
                    }));
        _pending.clear();
        _settleStreaming();
        if (!lastTurnInterrupted && turnStart != null) {
          // A provider that explicitly distinguishes commentary from the
          // final answer has already marked the text we can credit.
          if (_teamTurn == null ||
              !_items
                  .skip(turnStart)
                  .any(
                    (item) => item is AssistantTextItem && item.finalReply,
                  )) {
            _markFinalReply(floor: turnStart);
          }
        }
        lastOutcome = turnStart == null || unprompted
            ? null
            : (
                id: turnId,
                text: lastTurnInterrupted || unanswered
                    ? null
                    : _finalText(turnStart),
              );
        // No text or thought from an employee streams into the view. Publish
        // just one business reply once the real outcome has been captured.
        // Live kickoff receipts are already verified and presented by the host.
        if (_employee case final work?
            when _teamTurn == turnId &&
                !lastTeamTurnCancelled &&
                !_reviewPrompts.contains(turnId) &&
                turnMessage(turnId)?.queued == false) {
          _displayOrder().add((
            turnId,
            AssistantTextItem(
              work.reply(lastOutcome?.text),
              finalReply: true,
              at: finishedAt,
            ),
          ));
        }
        _employee = null;
        if (worked != null || finishedAt != null || usage != null) {
          _timeTurn(
            continuesTurnId ?? turnId,
            worked,
            usage,
            stopped: interrupted && !failed || lastTeamTurnCancelled,
            finishedAt: finishedAt,
            unprompted: unprompted,
            turnStart: turnStart,
            accumulate: continuesTurnId != null,
          );
        }
      case ItemUpserted(:final id, :final item, :final streaming):
        _put(id, item);
        streaming ? _streaming.add(id) : _streaming.remove(id);
      case TextDelta(:final id, :final offset, :final text, :final tokens):
        if (!_appendAt(id, offset, text, tokens)) return false;
      case ItemCompleted(:final id, :final item):
        if (item != null) _put(id, item);
        if (!_streaming.remove(id) && item == null) return false;
      case ItemRemoved(:final id):
        if (!_remove(id)) return false;
      case QueueReordered(:final ids):
        if (!_reorderQueued(ids)) return false;
      case HistoryPrepended(:final items):
        if (!_prepend(items)) return false;
      case InteractionRequested(:final request):
        _pending[request.id] = request;
      case InteractionResolved(:final requestId):
        if (_pending.remove(requestId) == null) return false;
      case FileEdited(:final change, :final turnId):
        edits.add((seq: event.seq, change: change, turnId: turnId));
      case PlanWritten(:final path):
        plan = (path: path, seq: event.seq);
      case ChangesReverted():
        revertedSeq = event.seq;
      case Rewound(:final index, :final itemId):
        final at = switch (itemId == null ? null : _indexOf[itemId]) {
          final live? => _historyCount + live,
          null
              when _view != null &&
                  index != null &&
                  index >= _historyCount &&
                  index < length =>
            _historyCount + _indexOf[_view![index - _historyCount].$1]!,
          null => index,
        };
        if (at == null) return false;
        _teamTurn = null;
        _employee = null;
        lastOutcome = null;
        _truncate(at);
      case ActivityReported(activity: final reported):
        activity = reported;
      case OutputReported(output: final reported):
        output = reported;
      case UsageReported(usage: final reported):
        usage = reported;
      case TasksReported(tasks: final reported):
        tasks = reported;
      case GoalReported(goal: final reported):
        goal = reported;
      case SwarmReported(swarm: final reported):
        if (swarm == null && reported != null) swarmSeq = event.seq;
        swarm = reported;
      case StatsReported(stats: final reported):
        stats = reported;
      // The session's, not the conversation's (see ChatSession.takeRenamed).
      case KernelInfoChanged() || SessionRenamed():
        return false;
    }
    version++;
    return true;
  }

  void _put(String id, ChatItem item) {
    final index = _indexOf[id];
    if (index != null) {
      _items[index] = switch ((_items[index], item)) {
        // Taken up where it was sent: when it was.
        (
          UserMessageItem(queued: true, sentAt: final sent?),
          final UserMessageItem taken,
        )
            when !taken.queued =>
          UserMessageItem(
            text: taken.text,
            images: taken.images,
            worked: taken.worked,
            usage: taken.usage,
            stopped: taken.stopped,
            sentAt: sent,
            finishedAt: taken.finishedAt,
            fromAgent: taken.fromAgent,
            fromSession: taken.fromSession,
          ),
        _ => item,
      };
      return;
    }
    if (item case UserMessageItem(queued: true) when !queuedInPlace) {
      _queued[id] = item;
      return;
    }
    // Taken up: after what came while it waited.
    _queued.remove(id);
    if (activeTurn == null &&
        (item is UserMessageItem || item is AssistantTextItem)) {
      // New prose outside a begun turn cannot be credited to the previous
      // assignment or silently replaced by a late local answer.
      _teamTurn = null;
    }
    _restoreView(item);
    final privateTurn =
        _employee != null || _reviewPrompts.contains(activeTurn);
    if (!_hidden(id) &&
        !(privateTurn &&
            (item is AssistantTextItem ||
                item is ThinkingItem ||
                item is NoticeItem && _employee != null))) {
      _view?.add((id, null));
    }
    _indexOf[id] = _items.length;
    _ids.add(id);
    _items.add(item);
  }

  bool _prepend(List<(String, ChatItem)> items) {
    final fresh = [
      for (final (id, item) in items)
        if (!_indexOf.containsKey(id)) (id, item),
    ];
    if (fresh.isEmpty) return false;
    for (final (_, item) in fresh) {
      _restoreView(item);
    }
    final visible = _view == null
        ? null
        : [
            for (final (id, _) in fresh)
              if (!_hidden(id)) (id, null),
          ];
    prepended += visible?.length ?? fresh.length;
    if (_activeTurnStart != null) {
      _activeTurnStart = _activeTurnStart! + fresh.length;
    }
    if (visible != null) _view!.insertAll(0, visible);
    _ids.insertAll(0, [for (final (id, _) in fresh) id]);
    _items.insertAll(0, [for (final (_, item) in fresh) item]);
    for (var i = 0; i < _ids.length; i++) {
      _indexOf[_ids[i]] = i;
    }
    return true;
  }

  bool _remove(String id) {
    if (_queued.remove(id) != null) return true;
    final index = _indexOf.remove(id);
    if (index == null) return false;
    _view?.removeWhere((row) => row.$1 == id);
    _reviewPrompts.remove(id);
    _teamText.remove(id);
    if (_teamTurn == id) {
      _teamTurn = null;
      _employee = null;
    }
    if (_activeTurnStart case final start? when index < start) {
      _activeTurnStart = start - 1;
    }
    _items.removeAt(index);
    _ids.removeAt(index);
    _streaming.remove(id);
    for (var i = index; i < _ids.length; i++) {
      _indexOf[_ids[i]] = i;
    }
    return true;
  }

  /// Id of the item at [index]; null for history or local presentations.
  String? idAt(int index) {
    if (index < _historyCount) return null;
    final at = index - _historyCount;
    final view = _view;
    if (view == null) return _ids[at];
    final (id, local) = view[at];
    return local == null ? id : null;
  }

  /// Item index of the item [id], if it is here.
  int? indexOf(String id) {
    final at = _view?.indexOf((id, null)) ?? _indexOf[id];
    return at == null || at < 0 ? null : _historyCount + at;
  }

  bool _appendAt(String id, int offset, String delta, int? deltaTokens) {
    final index = _indexOf[id];
    if (index == null) return false;
    final item = _items[index];
    final current = switch (item) {
      AssistantTextItem(:final raw) => raw,
      ThinkingItem(:final text) => text,
      _ => null,
    };
    // A gap would lose text: the delta is out of order, so wait for the
    // item to be completed whole.
    if (current == null || offset > current.length) return false;
    final fresh = offset + delta.length - current.length;
    if (fresh <= 0) return false;
    final merged = current + delta.substring(delta.length - fresh);
    _items[index] = switch (item) {
      ThinkingItem(:final tokens, :final seconds, :final startedAt) =>
        ThinkingItem(
          text: merged,
          tokens: math.max(tokens, deltaTokens ?? 0),
          seconds: seconds,
          startedAt: startedAt,
        ),
      final AssistantTextItem text => text.copyWith(raw: merged),
      _ => AssistantTextItem(merged),
    };
    return true;
  }

  /// Keeps how long turn [id] took, and what it spent, on the message that
  /// began it.
  /// The message that started turn [turnId] (its item's id); null when it
  /// is not listed.
  UserMessageItem? turnMessage(String turnId) => switch (_indexOf[turnId]) {
    final index? => switch (_items[index]) {
      final UserMessageItem message => message,
      _ => null,
    },
    null => null,
  };

  void _clearFinalReplies(String continuesTurnId) {
    final start = _indexOf[continuesTurnId];
    if (start == null) return;
    for (var i = start + 1; i < _items.length; i++) {
      if (_items[i] case final AssistantTextItem text when text.finalReply) {
        _items[i] = text.copyWith(finalReply: false);
      }
    }
  }

  void _timeTurn(
    String id,
    Duration? worked,
    TurnUsage? usage, {
    required bool stopped,
    DateTime? finishedAt,
    bool unprompted = false,
    int? turnStart,
    bool accumulate = false,
  }) {
    final index = _indexOf[id];
    if (index != null) {
      if (_items[index] case final UserMessageItem message) {
        _items[index] = message.copyWith(
          worked: accumulate
              ? (message.worked == null && worked == null
                    ? null
                    : (message.worked ?? Duration.zero) +
                          (worked ?? Duration.zero))
              : worked,
          usage: accumulate ? TurnUsage.merge(message.usage, usage) : usage,
          stopped: stopped,
          finishedAt: finishedAt ?? (accumulate ? message.finishedAt : null),
        );
      }
      return;
    }
    if (!unprompted) return;
    final floor = turnStart ?? 0;
    for (var i = _items.length - 1; i >= floor; i--) {
      switch (_items[i]) {
        case UserMessageItem(queued: true) ||
            KernelSwitchItem() ||
            NoticeItem(kind: NoticeKind.compaction) ||
            ThinkingItem():
          continue;
        case final AssistantTextItem text:
          _items[i] = text.copyWith(
            worked: worked,
            usage: usage,
            at: text.at ?? finishedAt,
          );
          return;
        default:
          return;
      }
    }
  }

  /// Marks the trailing assistant prose of a turn that finished normally as a
  /// completed reply, so later unprompted work (such as a queued teammate
  /// message) does not fold it back into the turn's work.
  void _markFinalReply({int floor = 0}) {
    var i = _items.length - 1;
    while (i >= floor &&
        (_items[i] is UserMessageItem &&
                (_items[i] as UserMessageItem).queued ||
            _items[i] is KernelSwitchItem ||
            _items[i] is NoticeItem &&
                (_items[i] as NoticeItem).kind == NoticeKind.compaction)) {
      i--;
    }
    for (; i >= floor; i--) {
      switch (_items[i]) {
        case final AssistantTextItem text when !text.finalReply:
          _items[i] = text.copyWith(finalReply: true);
        case AssistantTextItem() || ThinkingItem():
          continue;
        default:
          return;
      }
    }
  }

  /// Settles whatever was left streaming when its turn ended: a thought
  /// that never finished is shown as done.
  void _settleStreaming() {
    for (final id in _streaming) {
      final index = _indexOf[id];
      if (index == null) continue;
      if (_items[index] case ThinkingItem(
        :final text,
        :final tokens,
        :final startedAt,
        seconds: null,
      )) {
        final took = switch (startedAt) {
          final start? => DateTime.now().difference(start).inSeconds,
          null => 0,
        };
        _items[index] = ThinkingItem(
          text: text,
          tokens: tokens,
          seconds: math.max(1, took),
        );
      }
    }
    _streaming.clear();
  }

  void _truncate(int index) {
    if (index < _historyCount) {
      _historyCount = index;
      _items.clear();
      _ids.clear();
      _indexOf.clear();
    } else {
      final from = index - _historyCount;
      if (from >= _items.length) return;
      for (final id in _ids.sublist(from)) {
        _indexOf.remove(id);
      }
      _items.removeRange(from, _items.length);
      _ids.removeRange(from, _ids.length);
    }
    if (_activeTurnStart case final start? when start > _items.length) {
      _activeTurnStart = _items.length;
    }
    _view?.removeWhere((row) => !_indexOf.containsKey(row.$1));
    _reviewPrompts.removeWhere((id) => !_indexOf.containsKey(id));
    _teamText.removeWhere((id, _) => !_indexOf.containsKey(id));
    _streaming.removeWhere((id) => !_indexOf.containsKey(id));
    _pending.clear();
    // What the dropped turns changed goes with them.
    edits.clear();
  }
}
