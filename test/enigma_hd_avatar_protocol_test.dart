import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import '../lib/services/enigma_hd_avatar_protocol.dart';

void main() {
  const id = '0123456789abcdef0123456789abcdef';

  Uint8List header({int width = 1024, int height = 1024}) {
    final bytes = Uint8List(33);
    bytes.setAll(0, [137, 80, 78, 71, 13, 10, 26, 10]);
    final data = ByteData.sublistView(bytes);
    data.setUint32(8, 13);
    data.setUint32(12, 0x49484452);
    data.setUint32(16, width);
    data.setUint32(20, height);
    return bytes;
  }

  test('valid request round trip', () {
    final text = EnigmaHdAvatarProtocol.request(id)!;
    expect(EnigmaHdAvatarProtocol.parseRequest(text), id);
  });

  test('rejects invalid request IDs', () {
    for (final value in ['', 'abc', 'g' * 32, id + '0', '$id\n']) {
      expect(EnigmaHdAvatarProtocol.request(value), isNull);
    }
  });

  test('response framing round trip', () {
    final bytes = header();
    final text = EnigmaHdAvatarProtocol.response(id, bytes)!;
    final result = EnigmaHdAvatarProtocol.parseResponse(text);
    expect(result?.id, id);
    expect(result?.bytes, bytes);
  });

  test('rejects empty image', () {
    expect(EnigmaHdAvatarProtocol.response(id, Uint8List(0)), isNull);
  });

  test('rejects oversized image', () {
    final bytes = Uint8List(512 * 1024 + 1);
    bytes.setAll(0, header());
    expect(EnigmaHdAvatarProtocol.response(id, bytes), isNull);
  });

  test('rejects excessive dimensions', () {
    expect(EnigmaHdAvatarProtocol.response(id, header(width: 2049)), isNull);
    expect(EnigmaHdAvatarProtocol.response(id, header(height: 2049)), isNull);
  });

  test('accepts bounded dimensions', () {
    expect(
      EnigmaHdAvatarProtocol.validPng(header(width: 2048, height: 2048)),
      isTrue,
    );
  });

  test('rejects zero dimensions', () {
    expect(EnigmaHdAvatarProtocol.validPng(header(width: 0)), isFalse);
  });

  test('rejects invalid PNG signature', () {
    final bytes = header();
    bytes[0] = 0;
    expect(EnigmaHdAvatarProtocol.response(id, bytes), isNull);
  });

  test('rejects invalid PNG header', () {
    final bytes = header();
    ByteData.sublistView(bytes).setUint32(8, 99);
    expect(EnigmaHdAvatarProtocol.validPng(bytes), isFalse);
  });

  test('rejects malformed base64', () {
    expect(
      EnigmaHdAvatarProtocol.parseResponse(
        '${EnigmaHdAvatarProtocol.responsePrefix}$id:!!!',
      ),
      isNull,
    );
  });

  test('rejects incorrect response identifier', () {
    expect(
      EnigmaHdAvatarProtocol.parseResponse(
        '${EnigmaHdAvatarProtocol.responsePrefix}bad:${base64Encode(header())}',
      ),
      isNull,
    );
  });

  test('distinguishes protocol controls from normal messages', () {
    expect(
      EnigmaHdAvatarProtocol.isControl(EnigmaHdAvatarProtocol.capability),
      isTrue,
    );
    expect(
      EnigmaHdAvatarProtocol.isControl(EnigmaHdAvatarProtocol.request(id)!),
      isTrue,
    );
    expect(EnigmaHdAvatarProtocol.isControl('Hello'), isFalse);
  });
}
