import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/features/chat/providers/e2ee_room_status_provider.dart';

void main() {
  tearDown(() {
    ProtocolV2Service.instance.protocolV2EnabledOverride = null;
  });

  test('E2eeRoomStatus.isE2ee mengenali v2Ready dan menolak v2DowngradeBlocked',
      () {
    expect(E2eeRoomStatus.v2Ready.isE2ee, isTrue);
    expect(E2eeRoomStatus.v2DowngradeBlocked.isE2ee, isFalse);
  });

  test('configureForRoom v2 tidak downgrade diam-diam saat engine belum siap',
      () {
    ProtocolV2Service.instance.protocolV2EnabledOverride = true;
    final notifier = E2eeRoomStatusNotifier('room-v2-test');
    addTearDown(notifier.dispose);

    notifier.configureForRoom(isGroup: false, encryptionVersion: 2);
    expect(notifier.state, E2eeRoomStatus.v2DowngradeBlocked);
  });

  test('configureForRoom grup tetap memakai path v1/standar', () {
    ProtocolV2Service.instance.protocolV2EnabledOverride = true;
    final notifier = E2eeRoomStatusNotifier('group-v2-test');
    addTearDown(notifier.dispose);

    notifier.configureForRoom(isGroup: true, encryptionVersion: 1);
    expect(notifier.state, E2eeRoomStatus.groupE2eeReady);

    notifier.configureForRoom(isGroup: true, encryptionVersion: 0);
    expect(notifier.state, E2eeRoomStatus.groupServerEncrypted);
  });
}
