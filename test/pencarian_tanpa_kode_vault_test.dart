import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/services/session_visibility_gate.dart';
import 'package:mekaar_chat/data/models/contact_model.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/message_search_repository.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/chat/providers/message_search_provider.dart';
import 'package:mekaar_chat/features/chat/providers/private_vault_provider.dart';
import 'package:mekaar_chat/features/chat/screens/message_search_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeAuthRepository extends Fake implements AuthRepository {}

class _StubAuthNotifier extends AuthNotifier {
  _StubAuthNotifier() : super(_FakeAuthRepository()) {
    state = AuthState(
      isLoading: false,
      isPinSet: true,
    );
  }
}

class _FakeMessageSearchRepository implements MessageSearchRepository {
  @override
  Future<List<Message>> searchMessages({
    required String query,
    Set<String> excludedRoomIds = const {},
    int limit = 100,
    int offset = 0,
  }) async {
    return const [];
  }
}

List<File> _allLibDartFiles() {
  return Directory('lib')
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => f.path.endsWith('.dart'))
      .toList();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  testWidgets('kode_pencarian_tidak_membuka_vault_lagi', (tester) async {
    // 1. Penjaga struktural: _checkVaultPasscode, checkAnySlotPasscode, dan API passcode nol di lib/
    const removedSymbols = [
      '_checkVaultPasscode',
      'checkAnySlotPasscode',
      'hasPasscode',
      'setPasscode',
      'verifyPasscode',
      'hasSlotPasscode',
      'getSlotName',
      'setSlotName',
      'privateVaultPasscodeSetProvider',
    ];
    for (final file in _allLibDartFiles()) {
      final src = file.readAsStringSync();
      for (final sym in removedSymbols) {
        expect(
          RegExp('\\b$sym\\b').hasMatch(src),
          isFalse,
          reason: 'Simbol $sym masih ditemukan di ${file.path}',
        );
      }
    }

    // 2. Ketik kode lama pada kolom pencarian MessageSearchScreen -> vault tetap terkunci
    final container = ProviderContainer(
      overrides: [
        authProvider.overrideWith((_) => _StubAuthNotifier()),
        messageSearchRepositoryProvider.overrideWithValue(
          _FakeMessageSearchRepository(),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          home: MessageSearchScreen(),
        ),
      ),
    );
    await tester.pump();

    await tester.enterText(find.byType(TextField), 'secret777');
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pumpAndSettle();

    expect(container.read(unlockedVaultSlotsProvider), isEmpty);
    expect(container.read(privateVaultUnlockedProvider), isFalse);
    expect(find.text('Private Vault Terbuka'), findsNothing);

    // 3. Penyaringan sesi: kontak vault tersembunyi di sesi PIN kedua (guest), tampil di sesi utama (master)
    final vaultContact = ContactItem(
      id: 'c-vault',
      contactUserId: 'u-vault',
      displayName: 'Kontak Rahasia',
      username: 'rahasia',
      isVaulted: true,
      vaultSlot: 1,
      createdAt: DateTime.utc(2026, 12, 18),
    );
    final normalContact = ContactItem(
      id: 'c-normal',
      contactUserId: 'u-normal',
      displayName: 'Kontak Biasa',
      username: 'biasa',
      isVaulted: false,
      createdAt: DateTime.utc(2026, 12, 18),
    );

    const guestGate = SessionVisibilityGate(
      isGuest: true,
      isDuress: false,
      vaultedUserIds: {'u-vault'},
      vaultedRoomIds: {'r-vault'},
    );
    const masterGate = SessionVisibilityGate(
      isGuest: false,
      isDuress: false,
      vaultedUserIds: {'u-vault'},
      vaultedRoomIds: {'r-vault'},
    );

    final contacts = [vaultContact, normalContact];
    final guestVisible = guestGate.filterContacts(contacts);
    final masterVisible = masterGate.filterContacts(contacts);

    expect(guestVisible.map((c) => c.contactUserId), equals(['u-normal']));
    expect(
      masterVisible.map((c) => c.contactUserId),
      containsAll(['u-vault', 'u-normal']),
    );
  });
}
