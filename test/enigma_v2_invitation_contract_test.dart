import 'package:flutter_test/flutter_test.dart';
import '../lib/services/temporary_delivery_protocol.dart';
void main() {
  final data = <String,dynamic>{'success':true,'approvalVersion':1,'ownerApprovalRequired':true,'deliveryVersion':1,'asyncVersion':1,'deliveryProtocolVersion':2,'allowMessages':true,'allowCalls':false,'allowFiles':false};
  bool valid(Map<String,dynamic> d) => TemporaryDeliveryProtocol.confirmsV2Invitation(d,clientReady:true);
  test('V2 invitation accepted by V2 only', () {
    expect(valid(data),isTrue);
    expect(TemporaryDeliveryProtocol.confirmsRequestedMode(data,1,clientReady:true),isFalse);
    expect(TemporaryDeliveryProtocol.confirmsV2Invitation(data,clientReady:false),isFalse);
  });
  test('V2 rejects downgrade and malformed permissions', () {
    for(final patch in <Map<String,dynamic>>[{'success':false},{'approvalVersion':0},{'approvalVersion':1.0},{'ownerApprovalRequired':false},{'deliveryVersion':0},{'deliveryVersion':1.0},{'asyncVersion':null},{'asyncVersion':1.0},{'deliveryProtocolVersion':1},{'deliveryProtocolVersion':2.0},{'deliveryProtocolVersion':null},{'allowMessages':false},{'allowCalls':true},{'allowFiles':true},{'allowFiles':null}]) {
      expect(valid({...data,...patch}),isFalse,reason:patch.toString());
    }
    for(final key in data.keys) {
      expect(valid({...data}..remove(key)),isFalse,reason:key);
    }
  });
  test('Legacy queue remains compatible without downgrade', () {
    final v1 = <String,dynamic>{'success':true,'deliveryVersion':1,'allowMessages':true};
    expect(TemporaryDeliveryProtocol.confirmsRequestedMode(v1,1,clientReady:true),isTrue);
    expect(valid(v1),isFalse);
  });
}
