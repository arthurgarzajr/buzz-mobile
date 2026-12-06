import 'dart:async';
import 'dart:math';

import 'package:buzz_extension_api/buzz_extension_api.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;

import '../relay/relay.dart';
import 'app_extension_widgets.dart';

/// The identity extensions act as: the active community's key and relay.
final extensionIdentityProvider = Provider<ExtensionIdentity?>((ref) {
  final config = ref.watch(relayConfigProvider);
  final pubkey = pubkeyFromNsec(config.nsec);
  if (pubkey == null) return null;
  return ExtensionIdentity(pubkey: pubkey, relayUrl: config.wsUrl);
});

/// The facade every compiled-in extension receives.
final extensionHostProvider = Provider<ExtensionHost>((ref) {
  final host = AppExtensionHost._(
    ref,
    widgets: AppExtensionWidgets(markdown: ref.read(extensionMarkdownProvider)),
  );
  ref.listen(
    extensionIdentityProvider,
    (_, next) => host._identityChanged(next),
  );
  // A session rebuilt for the same identity (for example once sign-in
  // settles) drops its live subscriptions; reopen them on the new one.
  ref.listen(relaySessionProvider, (_, _) => host._sessionChanged());
  ref.onDispose(host._dispose);
  return host;
});

/// [ExtensionHost] over the app's relay session and signing key.
///
/// Extensions get events and identities, never the key, the session or app
/// state. Subscriptions belong to the identity they started under and end
/// when it changes, so an extension never mixes two identities' events. They
/// survive reconnects and session rebuilds for the same identity.
class AppExtensionHost implements ExtensionHost {
  AppExtensionHost._(this._ref, {required this.widgets});

  final Ref _ref;

  @override
  final ExtensionWidgets widgets;

  final _identityChanges = StreamController<ExtensionIdentity?>.broadcast();
  final _subscriptions = <_ExtensionSubscription>{};
  final _publishing = <String, Future<ExtensionEvent>>{};

  /// Increases when the identity changes, so streams drop what is still
  /// buffered for the previous one, including streams that already ended.
  var _identityEpoch = 0;

  @override
  ExtensionIdentity? get identity => _ref.read(extensionIdentityProvider);

  @override
  Stream<ExtensionIdentity?> get identityChanges => _identityChanges.stream;

  @override
  Stream<ExtensionEvent> subscribe(
    List<ExtensionFilter> filters, {
    void Function()? onStoredEventsDelivered,
  }) {
    final subscription = _ExtensionSubscription(
      filters,
      onStoredEventsDelivered: onStoredEventsDelivered,
      session: () => _ref.read(relaySessionProvider.notifier),
      hasIdentity: () => identity != null,
      identityEpoch: () => _identityEpoch,
      onDone: _subscriptions.remove,
    );
    _subscriptions.add(subscription);
    return subscription.stream;
  }

  @override
  Future<ExtensionEvent> publish(ExtensionUnsignedEvent event) async {
    final config = _ref.read(relayConfigProvider);
    final pubkey = pubkeyFromNsec(config.nsec);
    if (pubkey == null) {
      throw StateError('No active identity to publish as');
    }
    // Two identical events in the same second share an id, and the session
    // tracks one acknowledgement per id, so join the one already on its way.
    final createdAt =
        event.createdAt ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final id = nostr.Event.unsigned(
      pubkey: pubkey,
      kind: event.kind,
      content: event.content,
      createdAt: createdAt,
      tags: event.tags,
    ).id;
    final pending = _publishing[id];
    if (pending != null) return pending;
    final published = _submit(config.nsec, event, createdAt);
    _publishing[id] = published;
    try {
      return await published;
    } finally {
      _publishing.remove(id);
    }
  }

  Future<ExtensionEvent> _submit(
    String? nsec,
    ExtensionUnsignedEvent event,
    int createdAt,
  ) async {
    final relay = SignedEventRelay(
      session: _ref.read(relaySessionProvider.notifier),
      nsec: nsec,
    );
    NostrEvent? signed;
    // The relay's OK carries only the event id, so keep the signed event.
    try {
      await relay.submit(
        kind: event.kind,
        content: event.content,
        tags: event.tags,
        createdAt: createdAt,
        onSigned: (value) => signed = value,
      );
    } on RelayEventRejectedException catch (error, stackTrace) {
      Error.throwWithStackTrace(
        ExtensionPublishRejected(error.message),
        stackTrace,
      );
    } on RelayNotConnectedError catch (error, stackTrace) {
      // A StateError inside the app, but the API keeps StateError for "no
      // identity": this one is worth retrying.
      Error.throwWithStackTrace(
        ExtensionRelayUnavailable(error.message),
        stackTrace,
      );
    }
    return extensionEventFrom(signed!);
  }

  void _identityChanged(ExtensionIdentity? next) {
    _identityEpoch++;
    for (final subscription in _subscriptions.toList()) {
      subscription.close();
    }
    _identityChanges.add(next);
  }

  void _sessionChanged() {
    for (final subscription in _subscriptions.toList()) {
      subscription.reopenIfDropped();
    }
  }

  void _dispose() {
    _identityEpoch++;
    for (final subscription in _subscriptions.toList()) {
      subscription.close();
    }
    unawaited(_identityChanges.close());
  }
}

/// One [ExtensionHost.subscribe] stream: one relay subscription carrying
/// every filter, deduplicated by event id across reconnects and reopens.
class _ExtensionSubscription {
  _ExtensionSubscription(
    this._filters, {
    required void Function()? onStoredEventsDelivered,
    required RelaySessionNotifier Function() session,
    required bool Function() hasIdentity,
    required int Function() identityEpoch,
    required void Function(_ExtensionSubscription) onDone,
  }) : _session = session,
       _hasIdentity = hasIdentity,
       _identityEpoch = identityEpoch,
       _onDone = onDone,
       _newestByFilter = List<int?>.filled(_filters.length, null) {
    _controller = StreamController<Object>(onListen: _open, onCancel: close);
    // The end-of-stored-events marker travels in the stream, so the callback
    // runs only after the listener has every stored event, and never after
    // the listener has gone.
    stream = _controller.stream.transform(
      StreamTransformer.fromHandlers(
        handleData: (item, sink) {
          // A paused listener may still hold what arrived for an identity
          // that has since gone.
          if (identityEpoch() != _epoch) return;
          if (item is ExtensionEvent) {
            sink.add(item);
          } else {
            onStoredEventsDelivered?.call();
          }
        },
      ),
    );
  }

  /// How many event ids the stream remembers, once stored events are
  /// delivered, to drop repeats. Repeats then come only from the few seconds
  /// a resumed subscription asks for again, so this covers a burst, not the
  /// whole history. Until then every id is kept, because a reconnect asks for
  /// the full history again.
  static const seenCapacity = 4096;

  final List<ExtensionFilter> _filters;
  final RelaySessionNotifier Function() _session;
  final bool Function() _hasIdentity;
  final int Function() _identityEpoch;
  final void Function(_ExtensionSubscription) _onDone;
  late final StreamController<Object> _controller;
  late final Stream<ExtensionEvent> stream;
  final _cleanups = <void Function()>[];

  /// Recently delivered ids, oldest first (a set literal keeps order).
  final _seen = <String>{};
  var _closed = false;

  /// The host's identity epoch when the stream opened.
  int? _epoch;

  /// Whether every stored match has been delivered. Until then a reconnect
  /// or reopen asks for the full history again.
  var _storedDelivered = false;

  /// The newest `created_at` delivered that matches each filter. Each
  /// filter resumes from its own: a quiet filter must not skip what arrived
  /// late just because another filter is busy.
  final List<int?> _newestByFilter;

  /// The session's live-subscription owner the open REQ belongs to; null
  /// before [_open].
  Object? _owner;

  Future<void> _open() async {
    _epoch ??= _identityEpoch();
    // Reading the identity can be what notices it changed, which closes this
    // stream before the read returns.
    if (!_hasIdentity()) {
      _fail(StateError('No active identity to subscribe as'));
      return;
    }
    if (_closed) return;
    if (_filters.isEmpty) {
      _settleStored();
      return;
    }
    final session = _session();
    final owner = _owner = session.liveSubscriptionOwner;
    bool current() => !_closed && identical(_owner, owner);
    var refused = false;
    try {
      final cleanup = await session.subscribeWithStatus(
        _ExtensionReqFilter(_reopenFilters(), resumeFrom: _resumeFrom),
        _deliver,
        onClosed: (message) {
          refused = true;
          if (current()) _fail(ExtensionSubscriptionClosed(message));
        },
        // EOSE reports ready after its stored events are delivered.
        onStatusChanged: (status) {
          if (current() && status == RelaySubscriptionStatus.ready) {
            _settleStored();
          }
        },
      );
      // Cancelled or reopened while the REQ was opening.
      if (current()) {
        _cleanups.add(cleanup);
      } else {
        cleanup();
      }
    } on RelayClosedException catch (error, stackTrace) {
      // [onClosed] has already reported a refusal.
      if (!refused && current()) {
        _fail(ExtensionSubscriptionClosed(error.message), stackTrace);
      }
    } catch (error, stackTrace) {
      if (current()) _fail(error, stackTrace);
    }
  }

  /// The filters for a new REQ: as given until stored events are delivered,
  /// then each resumed from shortly before the newest event it matched.
  List<ExtensionFilter> _reopenFilters() => [
    for (final (index, filter) in _filters.indexed)
      switch (_resumeFrom(index)) {
        null => filter,
        final since => _resumed(filter, since),
      },
  ];

  /// Where filter [index] may resume from, or null to ask for all of it:
  /// before stored events are delivered, or while it has matched nothing.
  int? _resumeFrom(int index) {
    final newest = _newestByFilter[index];
    if (!_storedDelivered || newest == null) return null;
    return newest - relayReplaySkewSeconds;
  }

  void _settleStored() {
    if (_closed || _storedDelivered) return;
    _storedDelivered = true;
    while (_seen.length > seenCapacity) {
      _seen.remove(_seen.first);
    }
    _controller.add(const _StoredEventsDelivered());
  }

  void _fail(Object error, [StackTrace? stackTrace]) {
    if (_closed) return;
    _controller.addError(error, stackTrace);
    close();
  }

  /// Reopens the REQ when the session was rebuilt under it. Events seen
  /// before are not delivered again.
  void reopenIfDropped() {
    final owner = _owner;
    if (_closed || owner == null) return;
    if (identical(_session().liveSubscriptionOwner, owner)) return;
    // The rebuild already forgot the old REQ.
    _cleanups.clear();
    unawaited(_open());
  }

  void _deliver(NostrEvent event) {
    if (_closed) return;
    if (!_seen.add(event.id)) {
      // Keep a repeat fresh, so it is not the next to be forgotten.
      _seen
        ..remove(event.id)
        ..add(event.id);
      return;
    }
    if (_storedDelivered && _seen.length > seenCapacity) {
      _seen.remove(_seen.first);
    }
    for (final (index, filter) in _filters.indexed) {
      final newest = _newestByFilter[index];
      if ((newest == null || event.createdAt > newest) &&
          _matches(filter, event)) {
        _newestByFilter[index] = event.createdAt;
      }
    }
    _controller.add(extensionEventFrom(event));
  }

  void close() {
    if (_closed) return;
    _closed = true;
    for (final cleanup in _cleanups) {
      cleanup();
    }
    _cleanups.clear();
    _onDone(this);
    unawaited(_controller.close());
  }
}

/// Marks the end of stored events in a subscription's internal stream.
class _StoredEventsDelivered {
  const _StoredEventsDelivered();
}

/// The relay filter for [filter]. Omitted fields stay omitted on the wire,
/// so a filter without kinds or a limit means what NIP-01 says it means.
NostrFilter relayFilterFrom(ExtensionFilter filter) => _ExtensionRelayFilter(
  kinds: filter.kinds,
  authors: filter.authors,
  ids: filter.ids,
  limit: filter.limit,
  since: filter.since,
  until: filter.until,
  tags: {
    for (final MapEntry(:key, :value) in (filter.tags ?? const {}).entries)
      '#$key': value,
  },
);

/// [filter] narrowed to events from [since] on. A live-only filter
/// (`limit: 0`) stays as it is: its events can carry older timestamps, and
/// the relay would match them against the narrowed `since`.
ExtensionFilter _resumed(ExtensionFilter filter, int since) {
  if (filter.limit == 0) return filter;
  final until = filter.until;
  var resumed = max(filter.since ?? 0, since);
  if (until != null) resumed = min(resumed, until);
  return ExtensionFilter(
    ids: filter.ids,
    authors: filter.authors,
    kinds: filter.kinds,
    tags: filter.tags,
    since: max(0, resumed),
    until: until,
    limit: filter.limit,
  );
}

/// Whether [event] matches [filter] (NIP-01).
bool _matches(ExtensionFilter filter, NostrEvent event) {
  if (filter.ids case final ids? when !ids.contains(event.id)) return false;
  if (filter.authors case final authors? when !authors.contains(event.pubkey)) {
    return false;
  }
  if (filter.kinds case final kinds? when !kinds.contains(event.kind)) {
    return false;
  }
  if (filter.since case final since? when event.createdAt < since) {
    return false;
  }
  if (filter.until case final until? when event.createdAt > until) {
    return false;
  }
  for (final MapEntry(:key, :value) in (filter.tags ?? const {}).entries) {
    final tagged = event.tags.any(
      (tag) => tag.length > 1 && tag[0] == key && value.contains(tag[1]),
    );
    if (!tagged) return false;
  }
  return true;
}

ExtensionEvent extensionEventFrom(NostrEvent event) => ExtensionEvent(
  id: event.id,
  pubkey: event.pubkey,
  kind: event.kind,
  createdAt: event.createdAt,
  tags: event.tags,
  content: event.content,
  sig: event.sig,
);

/// Every filter of one [ExtensionHost.subscribe] call, sent in one REQ. The
/// relay matches each event once, against all of them, and applies each
/// filter's own limit.
class _ExtensionReqFilter extends NostrFilter {
  const _ExtensionReqFilter(this.filters, {required this.resumeFrom})
    : super(kinds: const [], limit: 0);

  final List<ExtensionFilter> filters;

  /// Where the filter at an index may resume from, or null to ask for all
  /// of it. Until the first EOSE that is every filter, or a reconnect would
  /// skip older stored events.
  final int? Function(int index) resumeFrom;

  /// The session's [since] comes from the newest event across all filters,
  /// so each filter resumes from the earlier of that and its own point.
  @override
  NostrFilter copyWithSince(int since) => _ExtensionReqFilter([
    for (final (index, filter) in filters.indexed)
      switch (resumeFrom(index)) {
        null => filter,
        final own => _resumed(filter, min(since, own)),
      },
  ], resumeFrom: resumeFrom);

  @override
  List<Map<String, dynamic>> toReqFilters() => [
    for (final filter in filters) relayFilterFrom(filter).toJson(),
  ];

  @override
  Map<String, dynamic> toJson() => toReqFilters().first;
}

class _ExtensionRelayFilter extends NostrFilter {
  const _ExtensionRelayFilter({
    required List<int>? kinds,
    super.authors,
    super.ids,
    int? limit,
    super.since,
    super.until,
    super.tags,
  }) : _anyKind = kinds == null,
       _defaultLimit = limit == null,
       super(kinds: kinds ?? const [], limit: limit ?? 0);

  final bool _anyKind;
  final bool _defaultLimit;

  @override
  Map<String, dynamic> toJson() {
    final json = super.toJson();
    if (_anyKind) json.remove('kinds');
    if (_defaultLimit) json.remove('limit');
    return json;
  }
}
