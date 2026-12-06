import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:fenyvo/services/temporary_trust_message.dart';

void main() {
  test('Request and decline are exact human-readable messages', () {
    expect(
      TemporaryTrustMessage.parse(TemporaryTrustMessage.requestText)?.kind,
      TemporaryTrustKind.request,
    );
    expect(
      TemporaryTrustMessage.parse(TemporaryTrustMessage.declineText)?.kind,
      TemporaryTrustKind.decline,
    );
    expect(TemporaryTrustMessage.parse('My normal text'), isNull);
  });

  test('Own username can be voluntarily revealed', () {
    final text = TemporaryTrustMessage.revealTextFor('AllaAlla1');
    expect(text, isNotNull);
    final parsed = TemporaryTrustMessage.parse(text!);
    expect(parsed?.kind, TemporaryTrustKind.reveal);
    expect(parsed?.username, 'AllaAlla1');
  });

  test('Avatar capability is an exact human-readable encrypted control', () {
    expect(
      TemporaryTrustMessage.parse(TemporaryTrustMessage.avatarCapabilityText)
          ?.kind,
      TemporaryTrustKind.avatarCapability,
    );
    expect(
      TemporaryTrustMessage.parse(
        '${TemporaryTrustMessage.avatarCapabilityText} extra',
      ),
      isNull,
    );
  });

  test('Bounded PNG avatar round trips without server metadata', () {
    const png =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jpZ8AAAAASUVORK5CYII=';
    final source = base64Decode(png);
    final text = TemporaryTrustMessage.avatarTextFor('AllaAlla1', source);
    expect(text, isNotNull);
    final control = TemporaryTrustMessage.parse(text!);
    expect(control?.kind, TemporaryTrustKind.avatar);
    expect(control?.username, 'AllaAlla1');
    expect(control?.avatarBytes, orderedEquals(source));
  });

  test('Rejects malformed, impersonating or oversized avatar frames', () {
    const pngHeader = <int>[137, 80, 78, 71, 13, 10, 26, 10];
    expect(TemporaryTrustMessage.avatarTextFor('../evil', pngHeader), isNull);
    expect(
      TemporaryTrustMessage.avatarTextFor('alice', <int>[1, 2, 3]),
      isNull,
    );
    expect(
      TemporaryTrustMessage.avatarTextFor(
        'alice',
        List<int>.filled(TemporaryTrustMessage.maxAvatarBytes + 1, 0),
      ),
      isNull,
    );
    final invalid = '${TemporaryTrustMessage.avatarPrefix}alice:not-base64';
    expect(TemporaryTrustMessage.looksLikeAvatarFrame(invalid), isTrue);
    expect(TemporaryTrustMessage.parse(invalid), isNull);
  });

  test('Rejects unsafely formatted profile data', () {
    expect(TemporaryTrustMessage.revealTextFor('name\nother'), isNull);
    expect(TemporaryTrustMessage.revealTextFor(''), isNull);
    expect(
      TemporaryTrustMessage.revealTextFor(List.filled(100, 'a').join()),
      isNull,
    );
    expect(
      TemporaryTrustMessage.parse('${TemporaryTrustMessage.requestText} extra'),
      isNull,
    );
  });
}
