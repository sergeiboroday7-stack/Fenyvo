import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../lib/services/temporary_chat_history_store.dart';
import '../lib/services/enigma_hd_avatar_protocol.dart';
import '../lib/services/enigma_hd_avatar_receipt.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final session = 'a' * 48;
  const request = '0123456789abcdef0123456789abcdef';
  const account = 'hd-test-account';
  const time = '2026-12-04T12:00:00Z';

  late TemporaryChatHistoryStore store;
  const storage = FlutterSecureStorage();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    store = TemporaryChatHistoryStore(storage: storage);
  });

  String photo(int marker) {
    final bytes = Uint8List(512 * 1024);
    bytes.setAll(0, [137, 80, 78, 71, 13, 10, 26, 10]);
    final data = ByteData.sublistView(bytes);
    data.setUint32(8, 13);
    data.setUint32(12, 0x49484452);
    data.setUint32(16, 1024);
    data.setUint32(20, 1024);
    bytes[bytes.length - 1] = marker;
    return EnigmaHdAvatarProtocol.response(request, bytes)!;
  }

  Future<void> save(
    String text, {
    String id = 'message0001',
    bool enabled = true,
    bool outgoing = false,
    bool active = true,
    int? sequence = 1,
  }) => store.persistDelivery(
    accountId: account,
    sessionId: session,
    role: 'owner',
    expiresAt: null,
    unlimited: true,
    outgoing: outgoing,
    compactHd: enabled,
    isCurrent: () => active,
    payload: {
      'sessionId': session,
      'messageId': id,
      'time': time,
      'text': text,
      if (sequence != null) 'sequence': sequence,
    },
  );

  Future<List<Map<String, String>>> rows({bool outgoing = false}) =>
      store.readDelivery(
        accountId: account,
        sessionId: session,
        role: 'owner',
        expiresAt: null,
        unlimited: true,
        outgoing: outgoing,
        isCurrent: () => true,
      );

  test('HD image stored only as compact receipt', () async {
    final original = photo(1);
    await save(original);
    final result = await rows();
    expect(result.length, 1);
    expect(result.single['text']!.length, lessThan(100));
    expect(
      EnigmaHdAvatarReceipt.matches(result.single['text']!, original),
      isTrue,
    );
    final raw = await storage.readAll();
    expect(raw.values.join().length, lessThan(500));
  });

  test('duplicate delivery is idempotent', () async {
    final text = photo(2);
    await save(text);
    await save(text);
    expect((await rows()).length, 1);
  });

  test('conflicting duplicate rejected', () async {
    await save(photo(3));
    await expectLater(save(photo(4)), throwsA(isA<FormatException>()));
    expect((await rows()).length, 1);
  });

  test('HD rejected without V2 opt in', () async {
    await expectLater(
      save(photo(1), enabled: false),
      throwsA(isA<FormatException>()),
    );
    expect(await rows(), isEmpty);
  });

  test('HD rejected without sequence', () async {
    await expectLater(
      save(photo(1), sequence: null),
      throwsA(isA<FormatException>()),
    );
  });

  test('revoked session cannot persist HD', () async {
    await expectLater(save(photo(1), active: false), throwsStateError);
    expect(await rows(), isEmpty);
  });

  test('ordinary message remains unchanged', () async {
    await save('Hello FENYVO');
    expect((await rows()).single['text'], 'Hello FENYVO');
  });

  test('many HD deliveries leave room for messages', () async {
    for (var i = 0; i < 12; i++) {
      await save(photo(i), id: 'hdmessage$i', sequence: i + 1);
    }
    await save('Normal message', id: 'normal0001', sequence: 13);
    expect((await rows()).length, 13);
    expect((await rows()).last['text'], 'Normal message');
    expect((await storage.readAll()).values.join().length, lessThan(5000));
  });

  test('cleanup removes incoming and outgoing receipts', () async {
    await save(photo(1));
    await save(photo(2), outgoing: true);
    await store.deleteDelivery(
      accountId: account,
      sessionId: session,
      role: 'owner',
    );
    expect(await rows(), isEmpty);
    expect(await rows(outgoing: true), isEmpty);
    expect(await storage.readAll(), isEmpty);
  });
}
