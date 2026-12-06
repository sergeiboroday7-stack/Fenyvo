import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fenyvo/services/screen_security_service.dart';

void main() {
  test('regular chat cannot disable an active ENIGMA lease', () async {
    final calls = <bool>[];
    final controller = ScreenSecurityController((v) async { calls.add(v); });
    final owner = Object();
    await controller.acquire(owner);
    await controller.setRegular(false);
    expect(calls, [true, true]);
    await controller.release(owner);
    expect(calls.last, false);
  });

  test('two ENIGMA screens retain protection until last release', () async {
    final calls = <bool>[];
    final controller = ScreenSecurityController((v) async { calls.add(v); });
    final a = Object(); final b = Object();
    await controller.acquire(a);
    await controller.acquire(b);
    await controller.release(a);
    expect(calls.last, true);
    await controller.release(b);
    expect(calls.last, false);
  });

  test('regular preference survives releasing an ENIGMA screen', () async {
    final calls = <bool>[];
    final controller = ScreenSecurityController((v) async { calls.add(v); });
    final owner = Object();
    await controller.setRegular(true);
    await controller.acquire(owner);
    await controller.release(owner);
    expect(calls.last, true);
  });

  test('native failure does not poison subsequent attempts', () async {
    var fail = true;
    final calls = <bool>[];
    final controller = ScreenSecurityController((v) async {
      if (fail) throw StateError('native failure');
      calls.add(v);
    });
    final owner = Object();
    await expectLater(controller.acquire(owner), throwsStateError);
    fail = false;
    await controller.acquire(owner);
    expect(calls.last, true);
    await controller.release(owner);
    expect(calls.last, false);
  });

  test('native writes remain ordered when navigation races', () async {
    final calls = <bool>[];
    final first = Completer<void>();
    final controller = ScreenSecurityController((v) async {
      calls.add(v);
      if (calls.length == 1) await first.future;
    });
    final owner = Object();
    final a = controller.acquire(owner);
    await Future<void>.delayed(Duration.zero);
    final b = controller.release(owner);
    expect(calls, [true]);
    first.complete();
    await Future.wait([a, b]);
    expect(calls, [true, false]);
  });
}
