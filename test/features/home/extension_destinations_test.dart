import 'dart:async';
import 'dart:math';

import 'package:buzz/features/agents/agents_page.dart';
import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channels_page.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/home/home_page.dart';
import 'package:buzz/features/home/messages_navigation_bar.dart';
import 'package:buzz/features/activity/inbox_unread_provider.dart';
import 'package:buzz/shared/extensions/extension_destination_button.dart';
import 'package:buzz/shared/extensions/extension_registry.dart';
import 'package:buzz/shared/me/default_agent.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/adaptive_conversation_pane.dart';
import 'package:buzz/shared/widgets/duo_toolbar.dart';
import 'package:buzz/shared/widgets/ios_navigation_bar.dart';
import 'package:buzz_extension_api/buzz_extension_api.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/fake_relay.dart';
import '../../helpers/widget_helpers.dart';

const _counterId = 'extension-destination-example.counter-counter';
const _tally = 'example.counter';
const _bonus = 'example.bonus';

void main() {
  testWidgets('extension destinations join the tab bar only when compiled in', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 47, bottom: 34);
    addTearDown(tester.view.reset);

    // With no extensions, the tab bar is exactly the Home and Messages tabs.
    await tester.pumpWidget(await _home(const []));
    await tester.pumpAndSettle();
    expect(find.byType(ExtensionDestinationButton), findsNothing);
    expect(find.bySemanticsIdentifier(RegExp('^extension-')), findsNothing);
    expect(
      tester
          .widget<Center>(
            find
                .ancestor(
                  of: find.byType(MessagesNavigationBar),
                  matching: find.byType(Center),
                )
                .first,
          )
          .child,
      isA<MessagesNavigationBar>(),
    );
    await tester.pumpWidget(const SizedBox.shrink());

    await tester.pumpWidget(await _home(const [_CounterExtension()]));
    await tester.pumpAndSettle();
    final entry = find.bySemanticsIdentifier(_counterId);
    expect(entry, findsOneWidget);
    expect(tester.getSemantics(entry).label, 'Counter');
    expect(
      find.ancestor(
        of: find.byType(ExtensionDestinationButton),
        matching: find.byType(Row),
      ),
      findsWidgets,
    );

    // Signed out of every community, the host refuses to read for anyone.
    // The page's header already clears the status bar, so the extension's
    // content sees no top inset to clear again.
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.text('Counter'), findsWidgets);
    expect(find.text('Acting as null'), findsOneWidget);
    expect(find.text('Top inset: 0.0'), findsOneWidget);
    expect(find.textContaining('No active identity'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byType(MessagesNavigationBar), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());

    // More destinations than fit beside the tabs scroll instead of
    // overflowing, and the last one still opens.
    await tester.pumpWidget(await _home(const [_ManyExtension()]));
    await tester.pumpAndSettle();
    await _openLast(tester);
    semantics.dispose();
  });

  testWidgets('extension destinations fit the iOS list pane and Duo rail', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final binding = TestWidgetsFlutterBinding.instance;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform_views,
      (_) async => null,
    );
    addTearDown(
      () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform_views,
        null,
      ),
    );
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    // An iPad in portrait keeps the tabs in the narrow list pane.
    tester.view.physicalSize = const Size(820, 1180);
    tester.view.viewPadding = const FakeViewPadding(top: 24, bottom: 20);
    tester.view.padding = tester.view.viewPadding;
    await tester.pumpWidget(await _home(const [_ManyExtension()]));
    await tester.pumpAndSettle();
    await _openLast(tester);
    await tester.pumpWidget(const SizedBox.shrink());

    // On an open Duo the rail holds the community, New and extension
    // buttons; an open conversation's own controls start below all of them.
    tester.view.physicalSize = const Size(951, 669);
    tester.view.viewPadding = const FakeViewPadding(right: 76);
    tester.view.padding = tester.view.viewPadding;
    await tester.pumpWidget(await _home(const [_CounterExtension()]));
    await tester.pumpAndSettle();
    tester
        .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar).first)
        .selectTab(MobileTab.messages);
    await tester.pumpAndSettle();
    ConversationPaneScope.maybeOf(
      tester.element(find.byType(ChannelsPage)),
    )!.open(
      'sample',
      (context) => DuoToolbarPortal(
        strip: DuoToolbarScope.maybeStripOf(context),
        active: true,
        actions: const [
          IosNavigationAction(label: 'Details', icon: Icons.info_outline),
        ],
        child: const ColoredBox(color: Colors.white),
      ),
    );
    await tester.pumpAndSettle();
    final button = tester.getRect(find.bySemanticsIdentifier(_counterId));
    final details = tester.getRect(
      find.byKey(const ValueKey('duo-toolbar-Details')),
    );
    expect(details.top, greaterThanOrEqualTo(button.bottom));
    await tester.tap(find.bySemanticsIdentifier(_counterId));
    await tester.pumpAndSettle();
    expect(find.text('Acting as null'), findsOneWidget);
    semantics.dispose();
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('an extension reads and publishes as the active identity', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final relay = FakeRelay();
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    relay.seed([
      relay.sign(
        kind: 1,
        content: 'from another member',
        createdAt: now - 60,
        tags: [
          ['t', _tally],
        ],
      ),
      // Only the second filter matches this one.
      relay.sign(
        kind: 7,
        createdAt: now - 50,
        tags: [
          ['t', _bonus],
        ],
      ),
      // Both filters match this one; it still counts once.
      relay.sign(
        kind: 7,
        createdAt: now - 40,
        tags: [
          ['t', _tally],
          ['t', _bonus],
        ],
      ),
    ]);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    await tester.pumpWidget(
      WidgetHelpers.testable(
        overrides: [
          ...relay.overrides,
          savedPrefsProvider.overrideWithValue(prefs),
          appLifecycleProvider.overrideWith(_Resumed.new),
          buzzExtensionsProvider.overrideWithValue(const [_CounterExtension()]),
        ],
        child: Consumer(
          builder: (context, ref, _) => Center(
            child: Row(
              children: [
                for (final destination in ref.watch(
                  extensionDestinationsProvider,
                ))
                  ExtensionDestinationButton(destination: destination),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // The replay stalls partway and the connection drops; the reconnect's
    // replay stalls too, and then the session is rebuilt. Until EOSE, both
    // the reconnect and the reopen ask for the whole history again, not just
    // what is newer than the events seen, and only then are stored events
    // delivered.
    relay
      ..stallReplay(_tally$, after: 1)
      ..stallReplay(_tally$, after: 2);
    await tester.tap(find.bySemanticsIdentifier(_counterId));
    await tester.pumpAndSettle();
    expect(find.text('Acting as ${relay.pubkey}'), findsOneWidget);
    expect(find.text('Count: 1'), findsOneWidget);
    relay.drop();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('Count: 2'), findsOneWidget);
    expect(find.textContaining('Stored:'), findsNothing);
    ProviderScope.containerOf(
      tester.element(find.text('Add')),
    ).invalidate(relaySessionProvider);
    await tester.pumpAndSettle();
    expect(find.text('Count: 3'), findsOneWidget);
    expect(find.text('from another member'), findsOneWidget);
    expect(find.text('Stored: 3 (1 signal)'), findsOneWidget);
    // All filters travel in one REQ each time. Omitted filter fields stay off
    // the wire, and tag letters gain `#`.
    final opened = _tallyReqs(relay.reqs).toList();
    expect(opened, hasLength(3));
    expect(
      opened,
      everyElement(
        equals([
          {
            '#t': [_tally],
          },
          {
            'kinds': [7],
            '#t': [_bonus],
          },
          {
            'kinds': [9],
            'limit': 0,
            '#t': [_tally],
          },
        ]),
      ),
    );

    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    final mine = relay.published.single;
    expect(mine.pubkey, relay.pubkey);
    expect(mine.content, 'tap');
    expect(mine.tags, [
      ['t', _tally],
    ]);
    expect(find.text('Published ${mine.id}'), findsOneWidget);
    // The relay's echo of our own event arrives once, live.
    expect(find.text('Count: 4'), findsOneWidget);

    // A live-only filter's events can carry older timestamps.
    relay.deliver(
      relay.sign(
        kind: 9,
        createdAt: now - 30,
        tags: [
          ['t', _tally],
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Count: 5'), findsOneWidget);

    // The same event twice in one second is one event: both calls complete.
    await tester.tap(find.text('Add twice'));
    await tester.pumpAndSettle();
    final twice = relay.published.last;
    expect(relay.published, hasLength(2));
    expect(find.text('Published ${twice.id} twice'), findsOneWidget);
    expect(find.text('Count: 6'), findsOneWidget);

    relay.rejectNext('blocked: not allowed');
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    expect(find.text('Rejected: blocked: not allowed'), findsOneWidget);
    expect(find.text('Count: 6'), findsOneWidget);

    // Offline, publishing fails as retryable, not as signed out.
    relay.drop();
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Unavailable: Relay unavailable'), findsOne);
    // Back online, the stream resumes shortly before the newest event it saw
    // instead of fetching history again.
    final reqsBefore = relay.reqs.length;
    // Each filter resumes from the newest event it matched.
    int newest(String tag) => relay.stored
        .where((event) => event.tags.any((t) => t[1] == tag))
        .map((event) => event.createdAt)
        .reduce(max);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(_tallyReqs(relay.reqs.skip(reqsBefore)), [
      _resumedFrom(
        newest(_tally) - relayReplaySkewSeconds,
        newest(_bonus) - relayReplaySkewSeconds,
      ),
    ]);
    expect(find.text('Count: 6'), findsOneWidget);

    // A session rebuilt for the same identity drops its REQs. The stream
    // reopens on the new one from where it was, without repeating what it
    // already showed or signalling stored events again.
    final rebuiltAt = relay.reqs.length;
    ProviderScope.containerOf(
      tester.element(find.text('Add')),
    ).invalidate(relaySessionProvider);
    await tester.pumpAndSettle();
    expect(_tallyReqs(relay.reqs.skip(rebuiltAt)), [
      _resumedFrom(
        newest(_tally) - relayReplaySkewSeconds,
        newest(_bonus) - relayReplaySkewSeconds,
      ),
    ]);
    expect(find.text('Count: 6'), findsOneWidget);
    expect(find.text('Stored: 3 (1 signal)'), findsOneWidget);
    relay.deliver(
      relay.sign(
        kind: 7,
        content: 'from a third member',
        createdAt: now,
        tags: [
          ['t', _tally],
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Count: 7'), findsOneWidget);

    // Leaving the destination cancels the stream, which closes its REQ.
    expect(relay.liveFilters.where(_tallies), hasLength(1));
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(relay.liveFilters.where(_tallies), isEmpty);

    // A refused REQ ends the stream with one typed error.
    relay.refuseReq(_tally$, 'restricted: not a member');
    await tester.tap(find.bySemanticsIdentifier(_counterId));
    await tester.pumpAndSettle();
    expect(
      find.text(
        'Errors: 1. Relay closed the subscription: restricted: not a member; '
        'subscription ended',
      ),
      findsOneWidget,
    );
    await tester.pageBack();
    await tester.pumpAndSettle();

    // Signing out ends the stream, so nothing read for the identity reaches
    // the extension afterwards, not even an event a paused listener had yet
    // to take. It ends while offline too.
    await tester.tap(find.bySemanticsIdentifier(_counterId));
    await tester.pumpAndSettle();
    expect(find.text('Count: 7'), findsOneWidget);
    await tester.tap(find.text('Pause'));
    relay.deliver(
      relay.sign(
        kind: 1,
        createdAt: now,
        tags: [
          ['t', _tally],
        ],
      ),
    );
    await tester.pumpAndSettle();
    relay.drop();
    await tester.pump();
    ProviderScope.containerOf(
      tester.element(find.text('Add')),
    ).read(relayConfigProvider.notifier).update(baseUrl: 'https://relay.test');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Resume'));
    await tester.pumpAndSettle();
    expect(find.text('Subscription ended'), findsOneWidget);
    expect(find.text('Count: 7'), findsOneWidget);
    expect(find.text('Acting as null'), findsOneWidget);
    semantics.dispose();
  });
}

bool _tally$(Map<String, dynamic> filter) =>
    filter['#t'] is List && filter['#t'][0] == _tally;

/// The filters of each REQ for the counter's subscription.
Iterable<List<Map<String, dynamic>>> _tallyReqs(Iterable<List<dynamic>> reqs) =>
    reqs
        .map((req) => req.skip(2).cast<Map<String, dynamic>>().toList())
        .where(_tallies);

/// The REQ filters of a resumed subscription.
List<Map<String, dynamic>> _resumedFrom(int tally, int bonus) => [
  {
    '#t': [_tally],
    'since': tally,
  },
  {
    'kinds': [7],
    '#t': [_bonus],
    'since': bonus,
  },
  {
    'kinds': [9],
    'limit': 0,
    '#t': [_tally],
  },
];

bool _tallies(List<Map<String, dynamic>> filters) => filters.any(_tally$);

/// Scrolls to the last of [_ManyExtension]'s destinations and opens it.
Future<void> _openLast(WidgetTester tester) async {
  final last = find.bySemanticsIdentifier(
    'extension-destination-example.many-5',
  );
  expect(tester.takeException(), isNull);
  await tester.ensureVisible(last);
  await tester.pumpAndSettle();
  await tester.tap(last);
  await tester.pumpAndSettle();
  expect(find.text('Destination 5'), findsWidgets);
  // iOS draws its back button natively, so pop the page directly.
  Navigator.of(tester.element(find.text('Destination 5').last)).pop();
  await tester.pumpAndSettle();
}

Future<Widget> _home(List<BuzzExtension> extensions) async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  return ProviderScope(
    overrides: [
      savedPrefsProvider.overrideWithValue(prefs),
      buzzExtensionsProvider.overrideWithValue(extensions),
      inboxHasUnreadProvider.overrideWithValue(false),
      defaultAgentProvider.overrideWith((ref) => Stream.value(null)),
      channelsProvider.overrideWith(_Channels.new),
      appLifecycleProvider.overrideWith(_Resumed.new),
    ],
    child: MaterialApp(
      theme: AppTheme.light(),
      home: HomePage(
        onAgents: showAgents,
        openBestieConversation: (_, _, _) async {},
        settingsPageBuilder: (_) => const SizedBox.shrink(),
      ),
    ),
  );
}

/// A fictional extension: a shared tally anyone in the community can add to.
class _CounterExtension extends BuzzExtension {
  const _CounterExtension();

  @override
  String get id => 'example.counter';

  @override
  List<ExtensionDestination> destinations(ExtensionHost host) => [
    ExtensionDestination(
      id: 'counter',
      label: 'Counter',
      icon: Icons.exposure_plus_1,
      builder: (_) => _CounterPage(host: host),
    ),
  ];
}

/// A fictional extension with more destinations than fit in a tab row.
class _ManyExtension extends BuzzExtension {
  const _ManyExtension();

  @override
  String get id => 'example.many';

  @override
  List<ExtensionDestination> destinations(ExtensionHost host) => [
    for (var index = 1; index <= 5; index++)
      ExtensionDestination(
        id: '$index',
        label: 'Destination $index',
        icon: Icons.star_outline,
        builder: (_) => Text('Destination $index'),
      ),
  ];
}

class _CounterPage extends HookWidget {
  const _CounterPage({required this.host});

  final ExtensionHost host;

  @override
  Widget build(BuildContext context) {
    final events = useState(const <ExtensionEvent>[]);
    final status = useState('');
    final stored = useState<int?>(null);
    final signals = useState(0);
    final errors = useState(0);
    final subscription = useState<StreamSubscription<ExtensionEvent>?>(null);
    useEffect(() {
      final listening = host
          .subscribe(
            const [
              // Any kind: a tally may come from any client.
              ExtensionFilter(
                tags: {
                  't': [_tally],
                },
              ),
              ExtensionFilter(
                kinds: [7],
                tags: {
                  't': [_bonus],
                },
              ),
              // Live only: a resumed subscription leaves it unnarrowed.
              ExtensionFilter(
                kinds: [9],
                tags: {
                  't': [_tally],
                },
                limit: 0,
              ),
            ],
            onStoredEventsDelivered: () {
              stored.value = events.value.length;
              signals.value++;
            },
          )
          .listen(
            (event) => events.value = [...events.value, event],
            onError: (Object error) {
              errors.value++;
              status.value = 'Errors: ${errors.value}. $error';
            },
            onDone: () => status.value = status.value.isEmpty
                ? 'Subscription ended'
                : '${status.value}; subscription ended',
          );
      subscription.value = listening;
      return listening.cancel;
    }, [host]);
    Future<void> publish(Future<String> Function() send) async {
      try {
        status.value = await send();
      } on ExtensionPublishRejected catch (rejection) {
        status.value = 'Rejected: ${rejection.message}';
      } on ExtensionRelayUnavailable catch (error) {
        status.value = 'Unavailable: $error';
      } on StateError catch (error) {
        status.value = 'Signed out: $error';
      } catch (error) {
        status.value = '$error';
      }
    }

    Future<void> add() => publish(() async {
      final event = await host.publish(
        const ExtensionUnsignedEvent(
          kind: 1,
          tags: [
            ['t', _tally],
          ],
          content: 'tap',
        ),
      );
      return 'Published ${event.id}';
    });
    Future<void> addTwice() => publish(() async {
      final event = ExtensionUnsignedEvent(
        kind: 1,
        tags: const [
          ['t', _tally],
        ],
        content: 'twice',
        createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      );
      final [first, second] = await Future.wait([
        host.publish(event),
        host.publish(event),
      ]);
      return first.id == second.id
          ? 'Published ${first.id} twice'
          : 'Published two different events';
    });

    return Column(
      children: [
        Text('Acting as ${host.identity?.pubkey}'),
        Text('Top inset: ${MediaQuery.paddingOf(context).top}'),
        Text('Count: ${events.value.length}'),
        if (stored.value != null)
          Text('Stored: ${stored.value} (${signals.value} signal)'),
        for (final event
            in events.value
                .where((event) => event.content.isNotEmpty)
                .take(1)) ...[
          host.widgets.avatar(event.pubkey),
          host.widgets.displayName(event.pubkey),
          host.widgets.markdown(event.content),
        ],
        TextButton(onPressed: add, child: const Text('Add')),
        TextButton(onPressed: addTwice, child: const Text('Add twice')),
        TextButton(
          onPressed: () => subscription.value?.pause(),
          child: const Text('Pause'),
        ),
        TextButton(
          onPressed: () => subscription.value?.resume(),
          child: const Text('Resume'),
        ),
        Text(status.value),
      ],
    );
  }
}

class _Channels extends ChannelsNotifier {
  @override
  Future<List<Channel>> build() async => [
    Channel(
      id: 'channel',
      name: 'General',
      description: '',
      createdBy: 'owner',
      createdAt: DateTime(2026),
      memberCount: 1,
      visibility: 'open',
      channelType: 'stream',
      isMember: true,
    ),
  ];
}

class _Resumed extends AppLifecycleNotifier {
  @override
  AppLifecycleState build() => AppLifecycleState.resumed;
}
