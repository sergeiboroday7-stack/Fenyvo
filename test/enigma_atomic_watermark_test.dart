import 'package:flutter_test/flutter_test.dart';
import '../lib/services/temporary_receive_transaction.dart';
void main() {
  late Map<String, String> disk;
  late bool failWrite;
  late TemporaryReceiveTransaction tx;
  TemporaryReceiveTransaction open([String scope = 'enigma974']) => TemporaryReceiveTransaction(scope: scope, read: (key) async => disk[key], write: (key, value) async { if (failWrite) throw StateError('Write failed'); disk[key] = value; });
  setUp(() { disk = {}; failWrite = false; tx = open(); });
  Future<String> advance(int n, {bool outgoing = false}) => tx.updateState((state) async { TemporaryReceiveTransaction.advanceDeliveryWatermarkV2(state, outgoing: outgoing, sequence: n); state['ratchet-test'] = n.toString(); return 'ok'; });
  Future<int> watermark({bool outgoing = false}) => tx.deliveryWatermarkV2(outgoing: outgoing);
  test('initial counters are zero', () async { expect(await watermark(), 0); expect(await watermark(outgoing: true), 0); });
  test('incoming counter persists', () async { await advance(1); expect(await watermark(), 1); });
  test('outgoing counter is independent', () async { await advance(1); expect(await watermark(outgoing: true), 0); await advance(1, outgoing: true); expect(await watermark(outgoing: true), 1); });
  test('restart restores committed counter', () async { await advance(1); tx = open(); expect(await watermark(), 1); });
  test('ratchet and counter commit together', () async { await advance(1); tx = open(); expect(await tx.inspectState((s) async => s['ratchet-test']), '1'); expect(await watermark(), 1); });
  test('sequence gap leaves disk unchanged', () async { await advance(1); final before = Map<String, String>.from(disk); await expectLater(advance(3), throwsStateError); expect(disk, before); });
  test('counter rollback rejected', () async { await advance(1); await advance(2); await expectLater(advance(1), throwsStateError); expect(await watermark(), 2); });
  test('duplicate counter update is idempotent', () async { await advance(1); await advance(1); expect(await watermark(), 1); });
  test('failed write preserves old counter and ratchet', () async { await advance(1); final before = Map<String, String>.from(disk); failWrite = true; await expectLater(advance(2), throwsStateError); failWrite = false; tx = open(); expect(disk, before); expect(await watermark(), 1); });
  test('processing failure commits nothing', () async { await advance(1); final before = Map<String, String>.from(disk); await expectLater(tx.updateState((s) async { TemporaryReceiveTransaction.advanceDeliveryWatermarkV2(s, outgoing: false, sequence: 2); throw StateError('Processing failed'); }), throwsStateError); expect(disk, before); });
  test('account scopes remain independent', () async { await advance(1); final other = open('other-account'); expect(await other.deliveryWatermarkV2(outgoing: false), 0); });
  test('revocation removes committed state', () async { await advance(1); await advance(1, outgoing: true); await tx.revoke((key) async { disk.remove(key); }); expect(disk, isEmpty); await expectLater(watermark(), throwsStateError); await expectLater(advance(2), throwsStateError); });
  test('cleanup does not remove another scope', () async { await advance(1); final other = open('other-account'); await other.updateState((s) async { TemporaryReceiveTransaction.advanceDeliveryWatermarkV2(s, outgoing: false, sequence: 1); return 'ok'; }); await tx.revoke((key) async { disk.remove(key); }); expect(await other.deliveryWatermarkV2(outgoing: false), 1); });
  test('invalid stored watermark fails closed', () async { await tx.updateState((s) async { s['enigma_v2_incoming_watermark'] = 'invalid'; return 'ok'; }); await expectLater(watermark(), throwsFormatException); });
}
