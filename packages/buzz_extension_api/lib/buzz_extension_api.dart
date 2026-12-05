/// Compile-time extension API for Buzz mobile.
///
/// A build of the app lists its extensions in the app's extension registry
/// (`lib/extensions.dart`). Each [BuzzExtension] contributes top-level
/// [ExtensionDestination]s, and the app gives it an [ExtensionHost]: a narrow
/// facade over the active identity, its relay, and a few of the app's
/// widgets. Extensions never see keys, relay sessions or app state directly.
///
/// There is no runtime loading. Extensions are ordinary Dart packages compiled
/// into the app, so they are reviewed, versioned and shipped with the build
/// that includes them.
library;

import 'package:flutter/widgets.dart';

/// Version of this API. It increases only when a change could break an
/// existing extension; members added with defaults do not change it.
const int buzzExtensionApiVersion = 1;

/// One extension compiled into the app.
///
/// Implementations are usually `const` and stateless; per-session state
/// belongs to the widgets their destinations build.
abstract class BuzzExtension {
  const BuzzExtension();

  /// Stable, unique identifier, for example `'example.dashboard'`. It names
  /// the extension in accessibility identifiers and diagnostics, so keep it
  /// unchanged across releases.
  String get id;

  /// The top-level destinations this extension adds to the app's navigation.
  ///
  /// Called by the app when it builds its navigation. Keep it cheap and free
  /// of side effects; do work in the destination's widgets instead.
  List<ExtensionDestination> destinations(ExtensionHost host);
}

/// A top-level entry an extension adds to the app's navigation.
class ExtensionDestination {
  const ExtensionDestination({
    required this.id,
    required this.label,
    required this.icon,
    required this.builder,
  });

  /// Identifier unique within its extension, for example `'home'`.
  final String id;

  /// Short, user-visible label for the navigation entry.
  final String label;

  /// Icon for the navigation entry.
  final IconData icon;

  /// Builds the destination's page when the entry is selected.
  final WidgetBuilder builder;
}

/// What the app offers an extension.
abstract class ExtensionHost {
  /// The active identity, or `null` when there is no active community or
  /// identity.
  ExtensionIdentity? get identity;

  /// Emits whenever [identity] changes, including to `null`.
  Stream<ExtensionIdentity?> get identityChanges;

  /// Historical matches, then live events, deduplicated by id, from the
  /// active identity's relay.
  ///
  /// Cancelling the subscription closes the relay subscription. The stream
  /// survives reconnects, and ends when the active identity changes:
  /// subscribe again after [identityChanges] emits. It emits an error when
  /// there is no active identity or the relay refuses the subscription.
  Stream<ExtensionEvent> subscribe(List<ExtensionFilter> filters);

  /// Signs [event] with the active identity (the extension never sees keys),
  /// sends it to the active relay, and completes with the signed event once
  /// the relay accepts it.
  ///
  /// Throws when there is no active identity or the relay rejects the event.
  Future<ExtensionEvent> publish(ExtensionUnsignedEvent event);

  /// The app's own widgets, so extension pages match the rest of the app.
  ExtensionWidgets get widgets;
}

/// The identity an extension acts as.
class ExtensionIdentity {
  const ExtensionIdentity({required this.pubkey, required this.relayUrl});

  /// Public key, lowercase hex.
  final String pubkey;

  /// The WebSocket URL of the relay this identity's community uses.
  final String relayUrl;

  @override
  bool operator ==(Object other) =>
      other is ExtensionIdentity &&
      other.pubkey == pubkey &&
      other.relayUrl == relayUrl;

  @override
  int get hashCode => Object.hash(pubkey, relayUrl);

  @override
  String toString() => 'ExtensionIdentity($pubkey, $relayUrl)';
}

/// A relay filter (NIP-01).
class ExtensionFilter {
  const ExtensionFilter({
    this.ids,
    this.authors,
    this.kinds,
    this.tags,
    this.since,
    this.until,
    this.limit,
  });

  final List<String>? ids;
  final List<String>? authors;
  final List<int>? kinds;

  /// Tag filters keyed by the tag letter without `#`, for example
  /// `{'d': ['example'], 'h': ['<channel id>']}`.
  final Map<String, List<String>>? tags;

  /// Unix seconds.
  final int? since;

  /// Unix seconds.
  final int? until;

  /// Most stored events to return before live ones; `null` leaves it to the
  /// relay. Omitted fields are omitted from the relay filter too, so a filter
  /// without [kinds] matches every kind.
  final int? limit;
}

/// A signed relay event (NIP-01).
class ExtensionEvent {
  const ExtensionEvent({
    required this.id,
    required this.pubkey,
    required this.kind,
    required this.createdAt,
    required this.tags,
    required this.content,
    required this.sig,
  });

  final String id;
  final String pubkey;
  final int kind;

  /// Unix seconds.
  final int createdAt;
  final List<List<String>> tags;
  final String content;
  final String sig;
}

/// An event for the app to sign and publish.
class ExtensionUnsignedEvent {
  const ExtensionUnsignedEvent({
    required this.kind,
    required this.tags,
    required this.content,
    this.createdAt,
  });

  final int kind;
  final List<List<String>> tags;
  final String content;

  /// Unix seconds; the app uses the current time when `null`.
  final int? createdAt;
}

/// Widgets the app lends to extensions.
abstract class ExtensionWidgets {
  /// Renders [text] with the app's Markdown renderer.
  Widget markdown(String text);

  /// The avatar for [pubkey].
  Widget avatar(String pubkey, {double size = 32});

  /// The display name for [pubkey], falling back as the app does elsewhere.
  Widget displayName(String pubkey, {TextStyle? style});
}
