import 'package:buzz_extension_api/buzz_extension_api.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

class _ExampleExtension extends BuzzExtension {
  const _ExampleExtension();

  @override
  String get id => 'example.sample';

  @override
  List<ExtensionDestination> destinations(ExtensionHost host) => [
    ExtensionDestination(
      id: 'home',
      label: 'Sample',
      icon: const IconData(0xe000),
      builder: (_) => const SizedBox.shrink(),
    ),
  ];
}

void main() {
  test('an extension can be declared as a const value', () {
    const List<BuzzExtension> registry = [_ExampleExtension()];
    expect(buzzExtensionApiVersion, 1);
    expect(registry.single.id, 'example.sample');
  });
}
