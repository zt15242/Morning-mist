import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'mail_graph.dart';
import 'mail_imap.dart';
import 'mail_models.dart';
import 'mail_vault.dart';

/// Read-only inbox adapters. A page is acknowledged only when the caller
/// persists its cursor; no in-process sync position is needed to resume.
class DesktopMailGateway implements MailFolderGateway {
  DesktopMailGateway({MailVault? vault, GraphInbox? graph, ImapInbox? imap})
    : _vault = vault ?? MailVault(),
      _graph = graph ?? GraphInbox(),
      _imap = imap ?? ImapInbox();

  final MailVault _vault;
  final GraphInbox _graph;
  final ImapInbox _imap;
  final _pending = <String, Future<void>>{};
  bool _disposed = false;

  static final _email = RegExp(r'^[^\s@<>"\\]+@[^\s@<>"\\]+\.[^\s@<>"\\]+$');
  static final _clientId = RegExp(
    r'^[\da-f]{8}-[\da-f]{4}-[\da-f]{4}-[\da-f]{4}-[\da-f]{12}$',
  );

  static String _id(MailProvider provider, String email) =>
      sha256.convert(utf8.encode('${provider.name}:$email')).toString();

  static String _key(MailAccount account) => 'credential:${account.id}';

  void _checkOpen() {
    if (_disposed) throw const MailException(MailFailure.cancelled);
  }

  // Serialize refresh-token rotation with disconnect/reconnect for the same
  // inbox, without holding up sync of other accounts during a browser login.
  Future<T> _run<T>(String id, Future<T> Function() task) async {
    _checkOpen();
    final previous = _pending[id];
    final done = Completer<void>();
    _pending[id] = done.future;
    try {
      if (previous != null) await previous;
      _checkOpen();
      final result = await task();
      _checkOpen();
      return result;
    } on MailException {
      rethrow;
    } on TimeoutException {
      throw const MailException(MailFailure.network);
    } on IOException {
      throw const MailException(MailFailure.network);
    } catch (_) {
      // Never pass provider responses, auth codes, or delta URLs to logging.
      throw const MailException(MailFailure.invalidResponse);
    } finally {
      done.complete();
      if (_pending[id] == done.future) _pending.remove(id);
    }
  }

  @override
  Future<MailAccount> connect({
    required MailProvider provider,
    required String email,
    required String credential,
    required String clientId,
  }) async {
    final address = email.trim().toLowerCase();
    final microsoft = provider == MailProvider.microsoft;
    final app = microsoft ? clientId.trim().toLowerCase() : '';
    final password = credential.trim();
    if (address.length > 254 ||
        !_email.hasMatch(address) ||
        address.contains(RegExp(r'[^!-~]')) ||
        (microsoft
            ? !_clientId.hasMatch(app)
            : password.isEmpty ||
                  password.length > 512 ||
                  password.contains(RegExp(r'[^!-~]')))) {
      throw const MailException(MailFailure.configuration);
    }
    final account = MailAccount(
      id: _id(provider, address),
      provider: provider,
      email: address,
      clientId: app,
    );
    return _run(account.id, () async {
      // Check availability before prompting or sending any credential.
      await _vault.read(_key(account));
      _checkOpen();
      if (microsoft) {
        await _graph.connect(account, (token) => _save(account, token));
      } else {
        await _imap.connect(account, password);
        await _save(account, password);
      }
      return account;
    });
  }

  Future<void> _save(MailAccount account, String value) {
    _checkOpen();
    return _vault.write(_key(account), value);
  }

  Future<String> _credential(MailAccount account) async {
    if (account.id != _id(account.provider, account.email) ||
        account.days <= 0) {
      throw const MailException(MailFailure.configuration);
    }
    final secret = await _vault.read(_key(account));
    _checkOpen();
    if (secret == null || secret.isEmpty) {
      throw const MailException(MailFailure.credentials);
    }
    return secret;
  }

  @override
  Future<List<MailFolder>> listFolders(MailAccount account) =>
      _run(account.id, () async {
        final secret = await _credential(account);
        if (account.provider == MailProvider.microsoft) {
          return _graph.listFolders(
            account,
            secret,
            (token) => _save(account, token),
          );
        }
        return _imap.listFolders(account, secret);
      });

  @override
  Future<MailPage> sync(MailAccount account, {String folderId = 'inbox'}) =>
      _run(account.id, () async {
        final secret = await _credential(account);
        if (account.provider == MailProvider.microsoft) {
          return _graph.sync(
            account,
            secret,
            (token) => _save(account, token),
            folderId: folderId,
          );
        }
        return _imap.sync(account, secret, folderId: folderId);
      });

  @override
  Future<void> disconnect(MailAccount account) => _run(account.id, () async {
    _graph.forget(account.id);
    await _vault.delete(_key(account));
  });

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _graph.dispose();
    _imap.dispose();
  }
}
