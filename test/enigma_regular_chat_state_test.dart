import 'package:flutter_test/flutter_test.dart';

import '../lib/services/temporary_chat_hub.dart';
import '../lib/screens/temporary_chat_ui_guard.dart';

void main() {
  final expires = DateTime.now().add(const Duration(hours: 1));
  final a = List<String>.filled(48, 'a').join();
  final b = List<String>.filled(48, 'b').join();

  test('new session has no confirmed regular peer', () {
    final record = TemporaryChatRecord(a, 'owner', expires);
    expect(record.serverConfirmedRegularPeer, isNull);
    expect(record.regularChatOfferPending, isFalse);
  });

  test('confirmed peer is retained within the same record', () {
    final record = TemporaryChatRecord(a, 'owner', expires);
    record.serverConfirmedRegularPeer = 'bob';
    expect(record.serverConfirmedRegularPeer, 'bob');
  });

  test('different sessions never inherit confirmed peers', () {
    final first = TemporaryChatRecord(a, 'owner', expires);
    final second = TemporaryChatRecord(b, 'guest', expires);
    first.serverConfirmedRegularPeer = 'bob';
    expect(second.serverConfirmedRegularPeer, isNull);
  });

  test('account and transfer generation changes block live use', () {
    bool live(String account, int generation) => TemporaryChatUiGuard.live(
      authenticated: true,
      expectedOwner: 'alice',
      activeOwner: 'alice',
      expectedAccountId: 'account-a',
      activeAccountId: account,
      expectedGeneration: 4,
      activeGeneration: generation,
    );
    expect(live('account-a', 4), isTrue);
    expect(live('account-b', 4), isFalse);
    expect(live('account-a', 5), isFalse);
  });
}
