import 'package:flutter_test/flutter_test.dart';
import '../lib/services/temporary_receive_transaction.dart';
void main() {
  late Map<String, String> disk;
  late TemporaryReceiveTransaction tx;
  late bool failWrite;
  late int processed;
  TemporaryReceiveTransaction open() => TemporaryReceiveTransaction(scope: 'enigma976', read: (k) async => disk[k], write: (k,v) async { if(failWrite) throw StateError('Write failed'); disk[k]=v; });
  setUp(() { disk={}; failWrite=false; processed=0; tx=open(); });
  Future<String> process(int n,{bool outgoing=false}) => tx.processDeliveryV2(sequence:n,outgoing:outgoing,process:(state) async { processed++; state['ratchet-test']=n.toString(); return 'receipt-$n'; });
  Future<int> counter({bool outgoing=false}) => tx.deliveryWatermarkV2(outgoing:outgoing);
  test('sequence and receipt commit together',() async { expect(await process(1),'receipt-1'); expect(await counter(),1); expect(await tx.pendingIncoming(),hasLength(1)); });
  test('duplicate pending delivery does not process twice',() async { await process(1); await process(1); expect(processed,1); });
  test('restart recovers committed receipt',() async { await process(1); tx=open(); expect(await process(1),'receipt-1'); expect(processed,1); });
  test('sequence gap rejected',() async { await expectLater(process(2),throwsStateError); expect(await counter(),0); expect(processed,0); });
  test('incoming and outgoing remain independent',() async { await process(1); await process(1,outgoing:true); expect(await counter(),1); expect(await counter(outgoing:true),1); expect(await tx.pendingIncoming(),hasLength(1)); expect(await tx.pendingOutgoingReceipts(),hasLength(1)); });
  test('confirmed receipt can be removed',() async { await process(1); expect(await tx.retireDeliveryV2(sequence:1,outgoing:false),isTrue); expect(await tx.pendingIncoming(),isEmpty); expect(await counter(),1); });
  test('retired sequence cannot decrypt again',() async { await process(1); await tx.retireDeliveryV2(sequence:1,outgoing:false); tx=open(); await expectLater(process(1),throwsStateError); expect(processed,1); });
  test('duplicate retirement remains idempotent',() async { await process(1); await tx.retireDeliveryV2(sequence:1,outgoing:false); tx=open(); expect(await tx.retireDeliveryV2(sequence:1,outgoing:false),isTrue); });
  test('unknown future sequence cannot retire',() async { await process(1); expect(await tx.retireDeliveryV2(sequence:2,outgoing:false),isFalse); expect(await tx.pendingIncoming(),hasLength(1)); });
  test('failed commit preserves prior state',() async { await process(1); final before=Map<String,String>.from(disk); failWrite=true; await expectLater(process(2),throwsStateError); failWrite=false; tx=open(); expect(disk,before); expect(await counter(),1); });
  test('failed retirement preserves receipt',() async { await process(1); failWrite=true; await expectLater(tx.retireDeliveryV2(sequence:1,outgoing:false),throwsStateError); failWrite=false; tx=open(); expect(await tx.pendingIncoming(),hasLength(1)); });
  test('long running sequence does not accumulate retired receipts',() async { for(var n=1;n<=2000;n++){ await process(n); await tx.retireDeliveryV2(sequence:n,outgoing:false); } expect(await counter(),2000); expect(await tx.pendingIncoming(),isEmpty); expect(disk.values.single.length,lessThan(1024)); });
  test('revocation deletes sequence and pending receipts',() async { await process(1); await process(1,outgoing:true); await tx.revoke((k) async {disk.remove(k);}); expect(disk,isEmpty); await expectLater(process(2),throwsStateError); });
}
