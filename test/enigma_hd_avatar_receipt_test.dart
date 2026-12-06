import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import '../lib/services/enigma_hd_avatar_protocol.dart';
import '../lib/services/enigma_hd_avatar_receipt.dart';

void main() {
  const id = '0123456789abcdef0123456789abcdef';
  const otherId = 'abcdef0123456789abcdef0123456789';

  String response({int marker = 0}) {
    final bytes = Uint8List(512 * 1024);
    bytes.setAll(0, [137, 80, 78, 71, 13, 10, 26, 10]);
    final data = ByteData.sublistView(bytes);
    data.setUint32(8, 13);
    data.setUint32(12, 0x49484452);
    data.setUint32(16, 1024);
    data.setUint32(20, 1024);
    bytes[bytes.length - 1] = marker;
    return EnigmaHdAvatarProtocol.response(id, bytes)!;
  }

  test('capability receipt is valid', () {
    final receipt = EnigmaHdAvatarReceipt.compact(
      EnigmaHdAvatarProtocol.capability,
    )!;
    expect(EnigmaHdAvatarReceipt.validReceipt(receipt), isTrue);
  });

  test('request receipt is valid', () {
    final text = EnigmaHdAvatarProtocol.request(id)!;
    final receipt = EnigmaHdAvatarReceipt.compact(text)!;
    expect(EnigmaHdAvatarReceipt.matches(receipt, text), isTrue);
  });

  test('large response becomes compact receipt', () {
    final text = response();
    final receipt = EnigmaHdAvatarReceipt.compact(text)!;
    expect(text.length, greaterThan(600000));
    expect(receipt.length, lessThan(100));
    expect(receipt.contains(id), isFalse);
  });

  test('identical delivery has identical receipt', () {
    final text = response();
    expect(
      EnigmaHdAvatarReceipt.compact(text),
      EnigmaHdAvatarReceipt.compact(text),
    );
  });

  test('changed image does not match receipt', () {
    final receipt = EnigmaHdAvatarReceipt.compact(response())!;
    expect(
      EnigmaHdAvatarReceipt.matches(receipt, response(marker: 1)),
      isFalse,
    );
  });

  test('different request does not match receipt', () {
    final receipt = EnigmaHdAvatarReceipt.compact(
      EnigmaHdAvatarProtocol.request(id)!,
    )!;
    expect(
      EnigmaHdAvatarReceipt.matches(
        receipt,
        EnigmaHdAvatarProtocol.request(otherId)!,
      ),
      isFalse,
    );
  });

  test('normal chat messages are not compacted', () {
    expect(EnigmaHdAvatarReceipt.compact('Hello'), isNull);
  });

  test('malformed HD response is rejected', () {
    expect(
      EnigmaHdAvatarReceipt.compact(
        '${EnigmaHdAvatarProtocol.responsePrefix}$id:!!!',
      ),
      isNull,
    );
  });

  test('malformed receipt is rejected', () {
    expect(
      EnigmaHdAvatarReceipt.validReceipt('${EnigmaHdAvatarReceipt.prefix}bad'),
      isFalse,
    );
  });

  test('receipt cannot become an incoming HD control', () {
    final receipt = EnigmaHdAvatarReceipt.compact(response())!;
    expect(EnigmaHdAvatarProtocol.isControl(receipt), isFalse);
    expect(EnigmaHdAvatarReceipt.compact(receipt), isNull);
  });
}
