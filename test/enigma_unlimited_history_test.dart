import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../lib/services/temporary_chat_history_store.dart';
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const storage = FlutterSecureStorage();
  final id = List.filled(48, 'a').join();
  const account = 'enigma-test-account';
  const role = 'owner';
  late TemporaryChatHistoryStore store;
  late bool active;
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    store = TemporaryChatHistoryStore(storage: storage);
    active = true;
  });
  Map<String, dynamic> payload() => {'sessionId': id, 'messageId': 'enigma970', 'text': 'Test message', 'time': '2026-12-02T08:00:00Z'};
  Future<void> save({bool outgoing = false}) => store.persistDelivery(accountId: account, sessionId: id, role: role, expiresAt: null, unlimited: true, payload: payload(), outgoing: outgoing, isCurrent: () => active);
  Future<List<Map<String, String>>> read({bool outgoing = false}) => store.readDelivery(accountId: account, sessionId: id, role: role, expiresAt: null, unlimited: true, outgoing: outgoing, isCurrent: () => active);
  test('unlimited history persists without expiry', () async {
    await save(); expect(await read(), hasLength(1));
  });
  test('unlimited history survives store recreation', () async {
    await save(); store = TemporaryChatHistoryStore(storage: storage); expect(await read(), hasLength(1));
  });
  test('duplicate delivery stays idempotent', () async {
    await save(); await save(); expect(await read(), hasLength(1));
  });
  test('revoked session cannot read history', () async {
    await save(); active = false; expect(await read(), isEmpty);
  });
  test('revoked session cannot persist history', () async {
    active = false; await expectLater(save(), throwsStateError);
  });
  test('unlimited write requires authorization guard', () async {
    await expectLater(store.persistDelivery(accountId: account, sessionId: id, role: role, expiresAt: null, unlimited: true, payload: payload()), throwsStateError);
  });
  test('unlimited read requires authorization guard', () async {
    await save(); expect(await store.readDelivery(accountId: account, sessionId: id, role: role, expiresAt: null, unlimited: true), isEmpty);
  });
  test('contradictory expiry fails closed', () async {
    await expectLater(store.persistDelivery(accountId: account, sessionId: id, role: role, expiresAt: null, payload: payload()), throwsFormatException);
  });
  test('incoming and outgoing history are separate', () async {
    await save(); expect(await read(outgoing: true), isEmpty); await save(outgoing: true); expect(await read(), hasLength(1)); expect(await read(outgoing: true), hasLength(1));
  });
  test('cleanup removes both directions from secure storage', () async {
    await save(); await save(outgoing: true); await store.deleteDelivery(accountId: account, sessionId: id, role: role);
    final key = TemporaryChatHistoryStore.deliveryKey(account, id, role);
    expect(await storage.read(key: key), isNull);
    expect(await storage.read(key: key + '.outgoing'), isNull);
  });
  test('cleanup preserves another account', () async {
    await save();
    await store.persistDelivery(accountId: 'other-account', sessionId: id, role: role, expiresAt: null, unlimited: true, payload: payload(), isCurrent: () => true);
    await store.deleteDelivery(accountId: account, sessionId: id, role: role);
    expect(await storage.read(key: TemporaryChatHistoryStore.deliveryKey('other-account', id, role)), isNotNull);
  });
  test('repeated cleanup is safe', () async {
    await save(); await store.deleteDelivery(accountId: account, sessionId: id, role: role); await store.deleteDelivery(accountId: account, sessionId: id, role: role); expect(await read(), isEmpty);
  });
}
