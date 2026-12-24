import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/widgets/mekaar_about_section.dart';

void main() {
  group('MekaarAboutSection', () {
    testWidgets('owner/admin melihat tombol Ubah dan memicu onEdit', (tester) async {
      var editTapped = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(20),
              child: MekaarAboutSection(
                title: 'TENTANG',
                text: 'Grup koordinasi tim.',
                canEdit: true,
                onEdit: () => editTapped++,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('about_section_copy_button')), findsOneWidget);
      expect(find.byKey(const ValueKey('about_section_edit_button')), findsOneWidget);
      expect(find.byKey(const ValueKey('about_section_toggle_button')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('about_section_edit_button')));
      await tester.pumpAndSettle();
      expect(editTapped, 1);
    });

    testWidgets('member biasa bersifat read-only (tanpa tombol Ubah)', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Padding(
              padding: EdgeInsets.all(20),
              child: MekaarAboutSection(
                title: 'TENTANG',
                text: 'Grup koordinasi tim.',
                canEdit: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('about_section_copy_button')), findsOneWidget);
      expect(find.byKey(const ValueKey('about_section_edit_button')), findsNothing);
    });

    testWidgets('teks panjang default collapse dan bisa expand/collapse', (tester) async {
      const longText = 'Baris satu aturan grup.\n'
          'Baris dua aturan grup.\n'
          'Baris tiga aturan grup.\n'
          'Baris empat aturan grup.\n'
          'Baris lima aturan grup.';
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 320,
              child: Padding(
                padding: EdgeInsets.all(20),
                child: MekaarAboutSection(
                  title: 'TENTANG',
                  text: longText,
                  collapsible: true,
                  collapsedMaxLines: 3,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Lihat selengkapnya'), findsOneWidget);
      expect(find.byType(SelectableText), findsNothing);

      await tester.tap(find.byKey(const ValueKey('about_section_toggle_button')));
      await tester.pumpAndSettle();

      expect(find.text('Sembunyikan'), findsOneWidget);
      expect(find.byType(SelectableText), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('about_section_toggle_button')));
      await tester.pumpAndSettle();

      expect(find.text('Lihat selengkapnya'), findsOneWidget);
    });
  });

  test('Struktur migrasi 186 menegakkan owner/admin only & batas 2000 karakter', () {
    final sql = File(
      'supabase/migrations/186_harden_group_about_owner_admin_only.sql',
    ).readAsStringSync();
    expect(sql, contains('SECURITY DEFINER'));
    expect(sql, contains("v_caller_role NOT IN ('owner', 'admin')"));
    expect(sql, contains("ERRCODE = '42501'"));
    expect(sql, contains('2000'));
    expect(sql, contains("ERRCODE = '22023'"));
  });
}
