import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../widgets/frosted_app_bar.dart';
import '../widgets/frosted_scaffold.dart';
import 'app_extension_host.dart';
import 'extension_registry.dart';

/// The page an extension destination opens: the app's header and back
/// navigation around the extension's own content.
class ExtensionDestinationPage extends ConsumerWidget {
  const ExtensionDestinationPage({required this.destination, super.key});

  final HostedExtensionDestination destination;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Home stops listening while this page covers it. Keep the host, and
    // with it the identity and session listeners that end or reopen the
    // extension's subscriptions, alive while the page is open.
    ref.watch(extensionHostProvider);
    final label = destination.destination.label;
    return FrostedScaffold(
      appBar: FrostedAppBar(nativeTitle: label, title: Text(label)),
      body: Padding(
        padding: EdgeInsets.only(top: frostedAppBarHeight(context)),
        // The padding above already clears the status bar, so a scroll view
        // in the extension's page must not add it again.
        child: MediaQuery.removePadding(
          context: context,
          removeTop: true,
          child: Builder(builder: destination.destination.builder),
        ),
      ),
    );
  }
}
