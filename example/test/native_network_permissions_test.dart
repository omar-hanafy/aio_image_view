@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml.dart';

void main() {
  test('Android declares Internet access for the release gallery', () async {
    final file = File('android/app/src/main/AndroidManifest.xml');
    final manifest = XmlDocument.parse(await file.readAsString()).rootElement;
    final permissions = manifest.findElements('uses-permission');
    expect(
      permissions.map((element) => element.getAttribute('android:name')),
      contains('android.permission.INTERNET'),
    );
  });

  for (final configuration in ['DebugProfile', 'Release']) {
    test('macOS $configuration gallery allows outgoing connections', () async {
      final file = File('macos/Runner/$configuration.entitlements');
      final plist = XmlDocument.parse(await file.readAsString()).rootElement;
      final keys = plist.findElements('dict').single.findElements('key');
      final entitlement = keys.where(
        (key) => key.innerText == 'com.apple.security.network.client',
      );
      expect(entitlement.map((key) => key.nextElementSibling?.name.local), [
        'true',
      ]);
    });
  }
}
