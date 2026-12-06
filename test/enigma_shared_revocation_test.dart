import 'package:flutter_test/flutter_test.dart';

import '../lib/services/temporary_receive_transaction.dart';

void main() {
  test('revocation blocks another pre-existing transaction', () async {
    final disk = <String, String>{};
    TemporaryReceiveTransaction tx(String scope) => TemporaryReceiveTransaction(
      scope: scope,
      read: (k) async => disk[k],
      write: (k, v) async {
        disk[k] = v;
      },
    );
    final a = tx('shared-revoke-a');
    final b = tx('shared-revoke-a');
    await a.updateState((state) async {
      state['key'] = 'secret';
      return 'ok';
    });
    await a.revoke((k) async {
      disk.remove(k);
    });
    await expectLater(
      b.updateState((state) async {
        state['key'] = 'replacement';
        return 'ok';
      }),
      throwsStateError,
    );
    expect(disk, isEmpty);
  });
  test('revoking one scope preserves another scope', () async {
    final disk = <String, String>{};
    TemporaryReceiveTransaction tx(String scope) => TemporaryReceiveTransaction(
      scope: scope,
      read: (k) async => disk[k],
      write: (k, v) async {
        disk[k] = v;
      },
    );
    final a = tx('shared-revoke-b');
    final b = tx('shared-revoke-c');
    await b.updateState((state) async {
      state['key'] = 'keep';
      return 'ok';
    });
    await a.revoke((k) async {
      disk.remove(k);
    });
    expect(await b.inspectState((state) async => state['key']), 'keep');
  });
  test('failed deletion still blocks stale writes and can retry', () async {
    final disk = <String, String>{};
    TemporaryReceiveTransaction tx() => TemporaryReceiveTransaction(
      scope: 'shared-revoke-d',
      read: (k) async => disk[k],
      write: (k, v) async {
        disk[k] = v;
      },
    );
    final a = tx();
    final b = tx();
    await a.updateState((state) async {
      state['key'] = 'secret';
      return 'ok';
    });
    await expectLater(
      a.revoke((k) async {
        throw StateError('disk failure');
      }),
      throwsStateError,
    );
    await expectLater(b.updateState((state) async => 'bad'), throwsStateError);
    await a.revoke((k) async {
      disk.remove(k);
    });
    expect(disk, isEmpty);
  });
}
