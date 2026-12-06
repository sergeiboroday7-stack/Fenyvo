import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../lib/services/temporary_chat_history_store.dart';
import '../lib/services/temporary_trust_message.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final session = 'a' * 48;
  final expiry = DateTime.now().toUtc().add(const Duration(days: 1));
  final payload = <String, dynamic>{'sessionId': session,
    'messageId': 'message_1', 'text': 'test', 'time': DateTime.now().toUtc().toIso8601String()};
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  Future<void> persist(TemporaryChatHistoryStore s, Map<String, dynamic> p) =>
      s.persistDelivery(accountId: 'account', sessionId: session, role: 'owner',
          expiresAt: expiry, payload: p);
  Future<List<Map<String, String>>> read(TemporaryChatHistoryStore s) =>
      s.readDelivery(accountId: 'account', sessionId: session, role: 'owner', expiresAt: expiry);
  test('bounded avatar frame persists across reopen', () async {
    final bytes = [137, 80, 78, 71, 13, 10, 26, 10,
      ...List<int>.filled(TemporaryTrustMessage.maxAvatarBytes - 8, 0)];
    final frame = TemporaryTrustMessage.avatarTextFor('peer', bytes)!;
    expect(frame.length, greaterThan(4000));
    await persist(TemporaryChatHistoryStore(), {...payload, 'text': frame});
    expect((await read(TemporaryChatHistoryStore())).single['text'], frame);
  });
  test('oversized ordinary text and malformed avatar are rejected', () async {
    final s = TemporaryChatHistoryStore();
    await expectLater(persist(s, {...payload, 'text': 'x' * 4001}),
        throwsFormatException);
    await expectLater(persist(s, {...payload,
      'text': '${TemporaryTrustMessage.avatarPrefix}peer:bad!'}),
        throwsFormatException);
    expect(await read(s), isEmpty);
  });
  test('duplicate persists once across reopen' , () async {
    await persist(TemporaryChatHistoryStore(), payload);
    final reopened = TemporaryChatHistoryStore();
    await persist(reopened, payload);
    expect((await read(reopened)).single['text'], 'test');
  });
  test('conflicting ID fails without replacing history', () async {
    final s = TemporaryChatHistoryStore();
    await persist(s, payload);
    await expectLater(persist(s, {...payload, 'text': 'different'}), throwsFormatException);
    expect((await read(s)).single['text'], 'test');
  });
  test('legacy snapshot cannot overwrite delivery history', () async {
    final s = TemporaryChatHistoryStore();
    await persist(s, payload);
    await s.save(accountId: 'account', sessionId: session, role: 'owner', expiresAt: expiry, lines: []);
    expect((await read(s)).length, 1);
    expect(await s.readDelivery(accountId: 'other', sessionId: session, role: 'owner', expiresAt: expiry), isEmpty);
    await s.deleteDelivery(accountId: 'account', sessionId: session, role: 'owner');
    expect(await read(s), isEmpty);
  });
  test('invalid session and expired history rejected', () async {
    final s = TemporaryChatHistoryStore();
    await expectLater(persist(s, {...payload, 'sessionId': 'wrong'}), throwsFormatException);
    await expectLater(s.persistDelivery(accountId: 'account', sessionId: session, role: 'owner',
        expiresAt: DateTime.utc(2000), payload: payload), throwsStateError);
    expect(await read(s), isEmpty);
  });
  test('confirmed outgoing history is separate and idempotent', () async {
    final s = TemporaryChatHistoryStore();
    await persist(s, payload);
    Future<void> outgoing() => s.persistDelivery(accountId: 'account',
      sessionId: session, role: 'owner', expiresAt: expiry,
      payload: {...payload, 'text': 'outgoing'}, outgoing: true);
    await outgoing();
    await outgoing();
    expect((await read(s)).single['text'], 'test');
    Future<List<Map<String, String>>> sent() => s.readDelivery(accountId: 'account',
      sessionId: session, role: 'owner', expiresAt: expiry, outgoing: true);
    expect((await sent()).single['text'], 'outgoing');
    await s.deleteDelivery(accountId: 'account', sessionId: session, role: 'owner');
    expect(await sent(), isEmpty);
  });

}
