import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/webrtc_config.dart';
import 'package:mekaar_chat/core/utils/call_e2ee_helper.dart';
import 'package:mekaar_chat/data/models/contact_model.dart';
import 'package:mekaar_chat/data/repositories/contact_repository.dart';
import 'package:mekaar_chat/data/repositories/private_contact_repository.dart';
import 'package:mekaar_chat/data/services/webrtc_signaling_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart' as app_auth;
import 'package:mekaar_chat/features/auth/providers/auto_lock_provider.dart';
import 'package:mekaar_chat/features/chat/providers/private_vault_provider.dart';
import 'package:mekaar_chat/features/chat/screens/call_screen.dart';
import 'package:mekaar_chat/features/chat/screens/incoming_call_screen.dart';
import 'package:mekaar_chat/features/chat/widgets/call_e2ee_badge.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _KnownVaultRepo extends Fake implements PrivateContactRepository {
  @override
  bool get isVaultCacheReady => true;
  @override
  bool get isNativeVaultSynced => true;
  @override
  Set<String> get cachedHiddenRoomIds => const <String>{};
  @override
  Set<String> get cachedHiddenContactUserIds => const <String>{};
  @override
  Future<void> preloadCache() async {}
  @override
  Future<Set<String>> getHiddenContactUserIds() async => const <String>{};
  @override
  Future<Set<String>> getHiddenRoomIds() async => const <String>{};
}

class _EmptyContacts extends StateNotifier<AsyncValue<List<ContactItem>>>
    implements ContactsNotifier {
  _EmptyContacts() : super(const AsyncValue.data(<ContactItem>[]));
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _UnlockedAuthNotifier extends StateNotifier<app_auth.AuthState>
    implements app_auth.AuthNotifier {
  _UnlockedAuthNotifier() : super(app_auth.AuthState());
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSupabaseClient extends SupabaseClient {
  _FakeSupabaseClient()
    : super('https://example.supabase.co', 'public-anon-key');
}

const _sampleLocalSdp = '''
v=0
o=- 123456 2 IN IP4 127.0.0.1
s=-
t=0 0
m=audio 9 UDP/TLS/RTP/SAVPF 111
a=fingerprint:sha-256 AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99
''';

const _sampleRemoteSdp = '''
v=0
o=- 654321 2 IN IP4 127.0.0.1
s=-
t=0 0
m=audio 9 UDP/TLS/RTP/SAVPF 111
a=fingerprint:SHA-256 11:22:33:44:55:66:77:88:99:aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99:aa:bb:cc:dd:ee:ff:00
''';

const _mitmRemoteSdp = '''
v=0
o=- 654321 2 IN IP4 127.0.0.1
s=-
t=0 0
m=audio 9 UDP/TLS/RTP/SAVPF 111
a=fingerprint:sha-256 FF:EE:DD:CC:BB:AA:99:88:77:66:55:44:33:22:11:00:FF:EE:DD:CC:BB:AA:99:88:77:66:55:44:33:22:11:00
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Paket 1 Celah #1 — CallE2eeHelper DTLS fingerprint binding', () {
    test(
      'extractDtlsFingerprintFromSdp mengekstrak & menormalisasi sha-256 fingerprint dari SDP',
      () {
        expect(CallE2eeHelper.extractDtlsFingerprintFromSdp(null), isNull);
        expect(CallE2eeHelper.extractDtlsFingerprintFromSdp('v=0\r\n'), isNull);

        final fp = CallE2eeHelper.extractDtlsFingerprintFromSdp(_sampleRemoteSdp);
        expect(
          fp,
          equals(
            'sha-256:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00',
          ),
        );
      },
    );

    test(
      'combineDtlsFingerprints simetris untuk pemanggil & penerima, null bila belum lengkap, dan emoji berubah jika 1 sisi di-MITM',
      () {
        final fpLocal = CallE2eeHelper.extractDtlsFingerprintFromSdp(
          _sampleLocalSdp,
        );
        final fpRemote = CallE2eeHelper.extractDtlsFingerprintFromSdp(
          _sampleRemoteSdp,
        );
        final fpMitm = CallE2eeHelper.extractDtlsFingerprintFromSdp(
          _mitmRemoteSdp,
        );

        expect(CallE2eeHelper.combineDtlsFingerprints(fpLocal, null), isNull);
        expect(CallE2eeHelper.combineDtlsFingerprints(null, fpRemote), isNull);

        final callerCombined = CallE2eeHelper.combineDtlsFingerprints(
          fpLocal,
          fpRemote,
        );
        final calleeCombined = CallE2eeHelper.combineDtlsFingerprints(
          fpRemote,
          fpLocal,
        );
        expect(callerCombined, isNotNull);
        expect(callerCombined, equals(calleeCombined));

        final mitmCombined = CallE2eeHelper.combineDtlsFingerprints(
          fpLocal,
          fpMitm,
        );
        expect(mitmCombined, isNotNull);
        expect(mitmCombined, isNot(equals(callerCombined)));

        final emojisCaller = CallE2eeHelper.getCallEmojis(
          callId: 'call-1',
          userId1: 'alice',
          userId2: 'bob',
          sdpFingerprint: callerCombined,
        );
        final emojisCallee = CallE2eeHelper.getCallEmojis(
          callId: 'call-1',
          userId1: 'bob',
          userId2: 'alice',
          sdpFingerprint: calleeCombined,
        );
        final emojisMitm = CallE2eeHelper.getCallEmojis(
          callId: 'call-1',
          userId1: 'alice',
          userId2: 'bob',
          sdpFingerprint: mitmCombined,
        );

        expect(emojisCaller.length, 8);
        expect(emojisCaller, equals(emojisCallee));
        expect(emojisCaller, isNot(equals(emojisMitm)));
      },
    );

    test(
      'WebRtcSignalingService memancarkan onDtlsFingerprintReady simetris saat SDP lokal & remote terisi',
      () {
        final caller = WebRtcSignalingService(
          _FakeSupabaseClient(),
          configuration: WebRtcConfig.buildIceConfiguration(),
        );
        final callee = WebRtcSignalingService(
          _FakeSupabaseClient(),
          configuration: WebRtcConfig.buildIceConfiguration(),
        );

        String? callerReady;
        String? calleeReady;
        caller.onDtlsFingerprintReady = (v) => callerReady = v;
        callee.onDtlsFingerprintReady = (v) => calleeReady = v;

        // Baru 1 SDP -> belum siap
        caller.recordSdpFingerprintsForTest(localSdp: _sampleLocalSdp);
        expect(callerReady, isNull);

        // SDP kedua datang -> langsung pancarkan gabungan
        caller.recordSdpFingerprintsForTest(remoteSdp: _sampleRemoteSdp);
        callee.recordSdpFingerprintsForTest(
          localSdp: _sampleRemoteSdp,
          remoteSdp: _sampleLocalSdp,
        );

        expect(callerReady, isNotNull);
        expect(callerReady, equals(calleeReady));
      },
    );

    testWidgets(
      'CallE2eeBadge menampilkan "Menyiapkan..." sebelum fingerprint ada, dan 8 emoji setelah terikat DTLS',
      (tester) async {
        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: CallE2eeBadge(
                callId: 'call-badge-1',
                myUserId: 'alice',
                remoteUserId: 'bob',
                chatName: 'Bob',
                sdpFingerprint: null,
              ),
            ),
          ),
        );

        expect(find.text('Menyiapkan...'), findsOneWidget);

        await tester.tap(find.text('Menyiapkan...'));
        await tester.pumpAndSettle();

        expect(find.textContaining('Menunggu pertukaran kunci DTLS'), findsOneWidget);
        expect(find.textContaining('terbukti 100% otentik'), findsNothing);

        await tester.tap(find.text('Mengerti'));
        await tester.pumpAndSettle();

        final combined = CallE2eeHelper.combineDtlsFingerprints(
          CallE2eeHelper.extractDtlsFingerprintFromSdp(_sampleLocalSdp),
          CallE2eeHelper.extractDtlsFingerprintFromSdp(_sampleRemoteSdp),
        );
        final expectedEmojis = CallE2eeHelper.getCallEmojis(
          callId: 'call-badge-1',
          userId1: 'alice',
          userId2: 'bob',
          sdpFingerprint: combined,
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: CallE2eeBadge(
                callId: 'call-badge-1',
                myUserId: 'alice',
                remoteUserId: 'bob',
                chatName: 'Bob',
                sdpFingerprint: combined,
              ),
            ),
          ),
        );

        expect(find.text('Menyiapkan...'), findsNothing);
        expect(find.text(expectedEmojis.join(' ')), findsOneWidget);
      },
    );
  });

  group('Paket 1 Celah #2 — Pemisahan state disconnected vs failed/closed', () {
    test(
      'disconnected dipetakan ke "Menyambung kembali..." tanpa flag error terminal',
      () {
        expect(
          localizedCallStatusLabel('disconnected'),
          equals('Menyambung kembali...'),
        );
        expect(isCallStatusErrorState('disconnected'), isFalse);
        expect(isCallStatusReconnectingState('disconnected'), isTrue);

        expect(localizedCallStatusLabel('failed'), equals('Koneksi terputus'));
        expect(isCallStatusErrorState('failed'), isTrue);
        expect(isCallStatusReconnectingState('failed'), isFalse);

        expect(localizedCallStatusLabel('closed'), equals('Koneksi terputus'));
        expect(isCallStatusErrorState('closed'), isTrue);
        expect(isCallStatusReconnectingState('closed'), isFalse);
      },
    );
  });

  group('Paket 2 Celah #6 — Tolak dengan pesan pada IncomingCallScreen', () {
    testWidgets(
      'Tombol "Tolak dengan pesan" tampil saat vault tidak terkunci & membuka 4 template balasan',
      (tester) async {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              privateContactRepositoryProvider.overrideWithValue(_KnownVaultRepo()),
              userContactsProvider.overrideWith((ref) => _EmptyContacts()),
              app_auth.authProvider.overrideWith((ref) => _UnlockedAuthNotifier()),
              autoLockControllerProvider.overrideWith((ref) => AutoLockController()),
            ],
            child: const MaterialApp(
              home: IncomingCallScreen(
                callId: 'call-quick-1',
                roomId: 'room-quick-1',
                callerId: 'user-normal',
                callerName: 'Siti',
                callType: 'voice',
                isVaultStatusKnown: true,
                isVaultLocked: false,
              ),
            ),
          ),
        );

        final quickReplyBtn = find.text('Tolak dengan pesan');
        expect(quickReplyBtn, findsOneWidget);

        await tester.ensureVisible(quickReplyBtn);
        await tester.tap(quickReplyBtn);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        for (final template in kIncomingCallQuickReplies) {
          expect(find.text(template), findsOneWidget);
        }
      },
    );

    testWidgets(
      'Tombol "Tolak dengan pesan" disembunyikan saat isVaultLocked: true (anti-kebocoran vault)',
      (tester) async {
        await tester.pumpWidget(
          const ProviderScope(
            child: MaterialApp(
              home: IncomingCallScreen(
                callId: 'call-quick-2',
                roomId: 'room-quick-2',
                callerId: 'user-vault',
                callerName: 'Kontak Rahasia',
                callType: 'video',
                isVaultLocked: true,
              ),
            ),
          ),
        );

        expect(find.text('Panggilan Masuk'), findsOneWidget);
        expect(find.text('Tolak dengan pesan'), findsNothing);
      },
    );
  });
}
