import 'dart:io';
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:solar_icons/solar_icons.dart';
import 'package:image_picker/image_picker.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:record/record.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import '../../../data/models/message_model.dart';
import '../../../data/services/aegis_shredder_service.dart';
import '../../../core/constants/candy_theme_tokens.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/comic_theme_tokens.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/eco_theme_tokens.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/mecha_theme_tokens.dart';
import '../../../core/constants/media_attachment_limits.dart';
import '../../../core/constants/neuro_theme_tokens.dart';
import '../../../core/constants/pixel_theme_tokens.dart';
import '../../../core/constants/typography.dart';
import '../../../core/constants/motion.dart';
import '../../../data/services/media_compressor.dart';
import '../../../data/services/media_metadata_stripper.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/widgets/animations.dart';
import '../../../core/widgets/bubbles/bubble_media_helper.dart';
import '../../../core/widgets/comic_theme_widgets.dart';
import '../../../core/widgets/mekaar_bottom_sheet.dart';
import '../../../core/widgets/mekaar_glass_blur_container.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/constants/standard_emojis.dart';
import '../../../data/models/emoji_pack_model.dart';
import '../providers/emoji_pack_provider.dart';
import '../../../core/theme/chat_preset_resolver.dart';
import '../../../core/utils/chat_text_formatter.dart';
import '../../../core/utils/error_resolver.dart';
import 'package:file_picker/file_picker.dart';
import 'package:google_fonts/google_fonts.dart';
import '../../settings/providers/chat_theme_provider.dart';
import '../../../data/models/chat_theme_model.dart';
import 'image_send_preview_sheet.dart';
import 'document_send_preview_sheet.dart';
import 'chat_location_picker_sheet.dart';
import '../screens/unified_camera_screen.dart';
import 'typing_indicator.dart';
import '../providers/e2ee_room_status_provider.dart';
import 'e2ee_security_chip.dart';

/// Mode aksi cepat tombol kanan pada chat composer (Mic atau Kamera).
enum QuickActionMode { mic, camera }

/// Fase sesi rekaman suara (`L3-4`): idle -> rekam / jeda -> pratinjau -> kirim/hapus.
enum _VoiceRecordingPhase { idle, recording, paused, preview }

class ChatComposer extends ConsumerStatefulWidget {
  final String? chatId;
  final TextEditingController controller;
  final Message? replyMessage;
  final String? replySenderName;
  final Message? editingMessage; // non-null when in edit mode
  final VoidCallback onSend;
  final VoidCallback onCancelReply;
  final VoidCallback? onCancelEdit;
  final Future<void> Function(
    File file,
    MessageType type, {
    String? caption,
    bool? isViewOnce,
    String? albumId,
  })?
  onSendMedia;
  final Future<void> Function(
    File file,
    MessageType type, {
    String? caption,
    bool? isViewOnce,
    String? albumId,
    String? mediaKind,
    bool preSanitized,
  })?
  onSendMediaWithMeta;
  final Future<void> Function({double? latitude, double? longitude})?
  onSendLocation;
  final Future<void> Function(int durationMinutes)? onShareLiveLocation;
  final List<GroupMentionCandidate> mentionCandidates;
  final AudioRecorder? audioRecorder;
  final AudioPlayer? voicePreviewPlayer;
  final Future<Directory> Function()? tempDirProvider;
  final Future<File> Function(File file)? audioCompressor;
  final Future<bool> Function(String path)? shredFile;
  final bool enabled;
  final bool canSend;
  final bool isOtherTyping;
  final FocusNode? focusNode;
  final ChatRoomThemeSpec? roomThemeSpec;
  final ValueChanged<bool>? onEmojiPanelVisibilityChanged;
  final E2eeRoomStatus? e2eeStatus;
  final VoidCallback? onRetryE2ee;
  final VoidCallback? onRestoreE2ee;

  const ChatComposer({
    super.key,
    this.chatId,
    required this.controller,
    required this.replyMessage,
    this.replySenderName,
    required this.onSend,
    required this.onCancelReply,
    this.editingMessage,
    this.onCancelEdit,
    this.onSendMedia,
    this.onSendMediaWithMeta,
    this.onSendLocation,
    this.onShareLiveLocation,
    this.mentionCandidates = const [],
    this.audioRecorder,
    this.voicePreviewPlayer,
    this.tempDirProvider,
    this.audioCompressor,
    this.shredFile,
    this.enabled = true,
    this.canSend = true,
    this.isOtherTyping = false,
    this.focusNode,
    this.roomThemeSpec,
    this.onEmojiPanelVisibilityChanged,
    this.e2eeStatus,
    this.onRetryE2ee,
    this.onRestoreE2ee,
  });

  @override
  ConsumerState<ChatComposer> createState() => ChatComposerState();
}

class ChatComposerState extends ConsumerState<ChatComposer> {
  final ImagePicker _picker = ImagePicker();
  QuickActionMode _quickActionMode = QuickActionMode.mic;
  double _quickActionDragDistance = 0.0;
  QuickActionMode get quickActionMode => _quickActionMode;
  FocusNode? _internalFocusNode;
  FocusNode get _effectiveFocusNode =>
      widget.focusNode ?? (_internalFocusNode ??= FocusNode());
  bool _isUploading = false;
  String? _uploadStatusText;
  bool _showEmojiPicker = false;
  List<String> _recentEmojis = [];
  final Map<String, GlobalKey> _standardEmojiCategoryKeys = {};

  AudioRecorder? _audioRecorder;
  _VoiceRecordingPhase _voicePhase = _VoiceRecordingPhase.idle;
  bool get _isVoiceSessionActive => _voicePhase != _VoiceRecordingPhase.idle;
  int _recordDuration = 0;
  Timer? _recordTimer;
  String? _recordingPath;
  double _recordingSwipeOffset = 0;
  static const double _recordingSwipeThreshold = 120;

  AudioPlayer? _internalPreviewPlayer;
  AudioPlayer? _listenedPreviewPlayer;
  StreamSubscription<PlayerState>? _previewStateSub;
  StreamSubscription<Duration>? _previewPosSub;
  StreamSubscription<Duration>? _previewDurSub;
  StreamSubscription<void>? _previewCompleteSub;
  bool _isPreviewPlaying = false;
  Duration _previewPosition = Duration.zero;
  Duration _previewTotalDuration = Duration.zero;

  String? _activeMentionQuery;

  AudioRecorder get _effectiveRecorder =>
      widget.audioRecorder ?? (_audioRecorder ??= AudioRecorder());

  AudioPlayer get _effectivePreviewPlayer =>
      widget.voicePreviewPlayer ?? (_internalPreviewPlayer ??= AudioPlayer());

  bool get _isEditMode => widget.editingMessage != null;
  bool get _hasText => widget.controller.text.trim().isNotEmpty;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onTextChanged);
    _effectiveFocusNode.addListener(_onFocusChanged);
    _loadRecentEmojis();
    _loadQuickActionMode();
  }

  @override
  void didUpdateWidget(covariant ChatComposer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onTextChanged);
      widget.controller.addListener(_onTextChanged);
      _activeMentionQuery = widget.mentionCandidates.isEmpty
          ? null
          : ChatTextFormatter.extractActiveMentionQuery(widget.controller.value);
    }
    if (oldWidget.focusNode != widget.focusNode) {
      (oldWidget.focusNode ?? _internalFocusNode)
          ?.removeListener(_onFocusChanged);
      _effectiveFocusNode.addListener(_onFocusChanged);
    }
  }

  void _onFocusChanged() {
    if (_effectiveFocusNode.hasFocus && _showEmojiPicker) {
      closeEmojiPicker();
    }
  }

  Future<void> _loadQuickActionMode() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString('chat_composer_quick_action_mode');
      if (saved == QuickActionMode.camera.name && mounted) {
        setState(() => _quickActionMode = QuickActionMode.camera);
      }
    } catch (_) {}
  }

  Future<void> _toggleQuickActionMode() async {
    HapticService.trigger(MekaarHapticIntent.selection);
    final nextMode = _quickActionMode == QuickActionMode.mic
        ? QuickActionMode.camera
        : QuickActionMode.mic;
    setState(() => _quickActionMode = nextMode);

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('chat_composer_quick_action_mode', nextMode.name);
    } catch (_) {}
  }

  /// Menutup panel emoji secara eksplisit (misalnya saat tombol Back ditekan)
  void closeEmojiPicker() {
    if (_showEmojiPicker) {
      setState(() => _showEmojiPicker = false);
      widget.onEmojiPanelVisibilityChanged?.call(false);
    }
  }

  Future<void> _loadRecentEmojis() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = prefs.getStringList('frequent_emojis') ?? [];
      if (mounted) {
        setState(() => _recentEmojis = list);
      }
    } catch (_) {}
  }

  Future<void> _saveRecentEmoji(String emoji) async {
    final updated = List<String>.from(_recentEmojis);
    updated.remove(emoji);
    updated.insert(0, emoji);
    if (updated.length > 16) {
      updated.removeLast();
    }
    if (mounted) {
      setState(() => _recentEmojis = updated);
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('frequent_emojis', updated);
    } catch (_) {}
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onTextChanged);
    _effectiveFocusNode.removeListener(_onFocusChanged);
    _internalFocusNode?.dispose();
    _recordTimer?.cancel();
    _cancelPreviewSubscriptions();
    _audioRecorder?.dispose();
    _internalPreviewPlayer?.dispose();
    final leftoverPath = _recordingPath;
    _recordingPath = null;
    if (leftoverPath != null) {
      unawaited(_shredPath(leftoverPath));
    }
    super.dispose();
  }

  Future<bool> _shredPath(String path) =>
      (widget.shredFile ?? AegisShredderService.instance.shredFile)(path);

  void _cancelPreviewSubscriptions() {
    _previewStateSub?.cancel();
    _previewPosSub?.cancel();
    _previewDurSub?.cancel();
    _previewCompleteSub?.cancel();
    _previewStateSub = null;
    _previewPosSub = null;
    _previewDurSub = null;
    _previewCompleteSub = null;
    _listenedPreviewPlayer = null;
  }

  void _ensurePreviewListeners(AudioPlayer player) {
    if (identical(_listenedPreviewPlayer, player)) return;
    _cancelPreviewSubscriptions();
    _listenedPreviewPlayer = player;
    _previewStateSub = player.onPlayerStateChanged.listen((state) {
      if (!mounted) return;
      setState(() => _isPreviewPlaying = state == PlayerState.playing);
    });
    _previewPosSub = player.onPositionChanged.listen((pos) {
      if (!mounted) return;
      setState(() => _previewPosition = pos);
    });
    _previewDurSub = player.onDurationChanged.listen((dur) {
      if (!mounted) return;
      if (dur > Duration.zero) {
        setState(() => _previewTotalDuration = dur);
      }
    });
    _previewCompleteSub = player.onPlayerComplete.listen((_) {
      if (!mounted) return;
      setState(() {
        _isPreviewPlaying = false;
        _previewPosition = Duration.zero;
      });
    });
  }

  void _handleSend() {
    if (!widget.canSend) {
      HapticService.trigger(MekaarHapticIntent.warning);
      MekaarSnackbar.info(context, 'Menyiapkan enkripsi kamar...');
      return;
    }
    final shouldKeepKeyboardFocus =
        !_showEmojiPicker && _effectiveFocusNode.hasFocus;
    widget.onSend();
    if (shouldKeepKeyboardFocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            !_showEmojiPicker &&
            _effectiveFocusNode.canRequestFocus) {
          _effectiveFocusNode.requestFocus();
        }
      });
    }
  }

  void _onTextChanged() {
    final nextMentionQuery = widget.mentionCandidates.isEmpty
        ? null
        : ChatTextFormatter.extractActiveMentionQuery(widget.controller.value);
    if (mounted) {
      setState(() => _activeMentionQuery = nextMentionQuery);
    }
  }

  String _formatDuration(int seconds) {
    final m = (seconds ~/ 60).toString().padLeft(2, '0');
    final s = (seconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  void _resetVoiceSessionState() {
    _voicePhase = _VoiceRecordingPhase.idle;
    _recordDuration = 0;
    _recordingSwipeOffset = 0;
    _isPreviewPlaying = false;
    _previewPosition = Duration.zero;
    _previewTotalDuration = Duration.zero;
  }

  void _startRecordTicker() {
    _recordTimer?.cancel();
    _recordTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _voicePhase == _VoiceRecordingPhase.recording) {
        setState(() => _recordDuration++);
      }
    });
  }

  Future<void> _startRecording() async {
    if (!widget.canSend) {
      HapticService.trigger(MekaarHapticIntent.warning);
      MekaarSnackbar.info(context, 'Menyiapkan enkripsi kamar...');
      return;
    }
    if (_isVoiceSessionActive) return;
    closeEmojiPicker();
    try {
      final recorder = _effectiveRecorder;
      final hasPermission = await recorder.hasPermission();
      if (!hasPermission) {
        if (mounted) {
          MekaarSnackbar.error(
            context,
            'Izin mikrofon diperlukan untuk merekam suara.',
          );
        }
        return;
      }

      final tempDir = await (widget.tempDirProvider ?? getTemporaryDirectory)();
      final path =
          '${tempDir.path}${Platform.pathSeparator}voice_${DateTime.now().millisecondsSinceEpoch}.m4a';
      _recordingPath = path;

      await recorder.start(
        const RecordConfig(
          encoder: AudioEncoder.aacLc,
          bitRate: 128000,
          sampleRate: 44100,
        ),
        path: path,
      );

      if (!mounted) return;
      setState(() {
        _voicePhase = _VoiceRecordingPhase.recording;
        _recordDuration = 0;
        _recordingSwipeOffset = 0;
        _isPreviewPlaying = false;
        _previewPosition = Duration.zero;
        _previewTotalDuration = Duration.zero;
      });
      _startRecordTicker();
    } catch (e) {
      debugPrint('Error starting recording: $e');
    }
  }

  Future<void> _pauseRecording() async {
    if (_voicePhase != _VoiceRecordingPhase.recording) return;
    _recordTimer?.cancel();
    try {
      await _effectiveRecorder.pause();
      if (!mounted) return;
      setState(() => _voicePhase = _VoiceRecordingPhase.paused);
    } catch (e) {
      debugPrint('Pause recording unsupported or failed, switching to preview: $e');
      await _stopForPreview();
    }
  }

  Future<void> _resumeRecording() async {
    if (_voicePhase != _VoiceRecordingPhase.paused) return;
    try {
      await _effectiveRecorder.resume();
      if (!mounted) return;
      setState(() => _voicePhase = _VoiceRecordingPhase.recording);
      _startRecordTicker();
    } catch (e) {
      debugPrint('Resume recording failed, switching to preview: $e');
      await _stopForPreview();
    }
  }

  Future<void> _stopForPreview() async {
    _recordTimer?.cancel();
    if (_voicePhase != _VoiceRecordingPhase.recording &&
        _voicePhase != _VoiceRecordingPhase.paused) {
      return;
    }

    try {
      final stoppedPath = await _effectiveRecorder.stop();
      final resolvedPath = (stoppedPath != null && stoppedPath.isNotEmpty)
          ? stoppedPath
          : _recordingPath;
      if (!mounted) return;
      if (resolvedPath == null || resolvedPath.isEmpty) {
        setState(() {
          _recordingPath = null;
          _resetVoiceSessionState();
        });
        return;
      }

      setState(() {
        _recordingPath = resolvedPath;
        _recordingSwipeOffset = 0;
        _voicePhase = _VoiceRecordingPhase.preview;
        _isPreviewPlaying = false;
        _previewPosition = Duration.zero;
        _previewTotalDuration = Duration(seconds: _recordDuration);
      });
    } catch (e) {
      debugPrint('Error stopping recording for preview: $e');
      if (mounted) {
        setState(_resetVoiceSessionState);
      }
    }
  }

  Future<void> _togglePreviewPlayback() async {
    if (_voicePhase != _VoiceRecordingPhase.preview || _recordingPath == null) {
      return;
    }
    try {
      final player = _effectivePreviewPlayer;
      _ensurePreviewListeners(player);
      if (_isPreviewPlaying) {
        await player.pause();
        if (mounted) setState(() => _isPreviewPlaying = false);
      } else {
        await player.play(DeviceFileSource(_recordingPath!));
        if (mounted) setState(() => _isPreviewPlaying = true);
      }
    } catch (e) {
      debugPrint('Error toggling voice preview playback: $e');
    }
  }

  Future<void> _sendVoicePreview() async {
    if (_voicePhase != _VoiceRecordingPhase.preview) return;
    final pathToSend = _recordingPath;
    try {
      await _listenedPreviewPlayer?.stop();
    } catch (_) {}

    if (mounted) {
      setState(() {
        _recordingPath = null;
        _resetVoiceSessionState();
      });
    } else {
      _recordingPath = null;
    }

    if (pathToSend == null || widget.onSendMedia == null) return;
    try {
      final file = File(pathToSend);
      if (file.existsSync() && file.lengthSync() > 0) {
        final compressed =
            await (widget.audioCompressor ?? MediaCompressor.compressAudio)(
              file,
            );
        await widget.onSendMedia!(compressed, MessageType.voice);
      }
    } catch (e) {
      debugPrint('Error sending voice preview: $e');
    } finally {
      try {
        await _shredPath(pathToSend);
      } catch (_) {}
    }
  }

  Future<void> _discardVoiceRecording() async {
    _recordTimer?.cancel();
    final currentPhase = _voicePhase;
    final pathToShred = _recordingPath;

    if (mounted) {
      setState(() {
        _recordingPath = null;
        _resetVoiceSessionState();
      });
    } else {
      _recordingPath = null;
    }

    try {
      if (currentPhase == _VoiceRecordingPhase.recording ||
          currentPhase == _VoiceRecordingPhase.paused) {
        await _effectiveRecorder.stop();
      } else if (currentPhase == _VoiceRecordingPhase.preview) {
        await _listenedPreviewPlayer?.stop();
      }
    } catch (e) {
      debugPrint('Error stopping recorder/player on discard: $e');
    }

    if (pathToShred != null) {
      try {
        await _shredPath(pathToShred);
      } catch (_) {}
    }
  }

  bool _isVideoXFile(XFile picked) {
    final path = picked.path.toLowerCase();
    final mime = picked.mimeType?.toLowerCase() ?? '';
    return mime.startsWith('video/') ||
        path.endsWith('.mp4') ||
        path.endsWith('.mov') ||
        path.endsWith('.m4v') ||
        path.endsWith('.avi') ||
        path.endsWith('.mkv') ||
        path.endsWith('.webm') ||
        path.endsWith('.3gp');
  }

  Future<void> _dispatchMedia(
    File file,
    MessageType type, {
    String? caption,
    bool? isViewOnce,
    String? albumId,
    String? mediaKind,
    bool preSanitized = false,
  }) {
    final metaHandler = widget.onSendMediaWithMeta;
    if (metaHandler != null) {
      return metaHandler(
        file,
        type,
        caption: caption,
        isViewOnce: isViewOnce,
        albumId: albumId,
        mediaKind: mediaKind,
        preSanitized: preSanitized,
      );
    }
    final fallbackHandler = widget.onSendMedia;
    if (fallbackHandler != null) {
      return fallbackHandler(
        file,
        type,
        caption: caption,
        isViewOnce: isViewOnce,
        albumId: albumId,
      );
    }
    return Future.value();
  }

  Future<void> _pickMediaFromGallery() async {
    if (widget.onSendMedia == null && widget.onSendMediaWithMeta == null) {
      return;
    }
    try {
      final pickedList = await _picker.pickMultipleMedia(
        limit: MediaAttachmentLimits.maxImagesPerBatch,
        imageQuality: 85,
        maxWidth: 1920,
        maxHeight: 1920,
        requestFullMetadata: false,
      );
      if (pickedList.isEmpty || !mounted) return;

      // Video hanya diizinkan pada pengiriman tunggal (ultra ketat); kompresi berlangsung
      // langsung di dalam bubble video dengan spinner & label "Mengompresi…".
      if (pickedList.length == 1 && _isVideoXFile(pickedList.single)) {
        final picked = pickedList.single;
        await _dispatchMedia(
          File(picked.path),
          MessageType.video,
          preSanitized: false,
        );
        return;
      }

      final imagePicks = pickedList.where((p) => !_isVideoXFile(p)).toList();
      if (imagePicks.length < pickedList.length && mounted) {
        MekaarSnackbar.warning(
          context,
          'Video tidak didukung pada lampiran jamak. Hanya foto yang dipilih (maks ${MediaAttachmentLimits.maxImagesPerBatch} foto).',
        );
      }
      if (imagePicks.isEmpty || !mounted) return;

      final cappedPicks = imagePicks.length >
              MediaAttachmentLimits.maxImagesPerBatch
          ? imagePicks.take(MediaAttachmentLimits.maxImagesPerBatch).toList()
          : imagePicks;
      if (imagePicks.length > MediaAttachmentLimits.maxImagesPerBatch &&
          mounted) {
        MekaarSnackbar.warning(
          context,
          'Maksimal ${MediaAttachmentLimits.maxImagesPerBatch} foto per pengiriman. ${imagePicks.length - MediaAttachmentLimits.maxImagesPerBatch} foto selebihnya dilewati.',
        );
      }

      setState(() {
        _isUploading = true;
        _uploadStatusText = cappedPicks.length > 1
            ? 'Mengompresi 1/${cappedPicks.length}...'
            : 'Mengompresi foto...';
      });

      final compressedFiles = <File>[];
      for (var i = 0; i < cappedPicks.length; i++) {
        if (!mounted) return;
        if (cappedPicks.length > 1) {
          setState(
            () => _uploadStatusText =
                'Mengompresi ${i + 1}/${cappedPicks.length}...',
          );
        }
        final compressed = await MediaCompressor.compressImage(
          File(cappedPicks[i].path),
        );
        compressedFiles.add(compressed);
      }

      if (!mounted) return;
      setState(() {
        _isUploading = false;
        _uploadStatusText = null;
      });

      final validated = MediaAttachmentLimits.validateBatch<File>(
        items: compressedFiles,
        sizeOf: (f) => f.existsSync() ? f.lengthSync() : 0,
        nameOf: (f) => f.path.split(Platform.pathSeparator).last,
        maxItems: MediaAttachmentLimits.maxImagesPerBatch,
      );
      if (validated.warnings.isNotEmpty && mounted) {
        MekaarSnackbar.warning(context, validated.warnings.first);
      }
      if (validated.accepted.isEmpty || !mounted) return;

      final result = await Navigator.of(context).push<ImageSendResult>(
        MaterialPageRoute(
          builder: (_) => ImageSendPreviewSheet.multi(
            imageFiles: validated.accepted,
            replyMessage: widget.replyMessage,
            onCancelReply: widget.onCancelReply,
            roomThemeSpec: widget.roomThemeSpec,
          ),
        ),
      );

      if (result == null || !mounted) return;

      final albumId = result.files.length > 1 ? const Uuid().v4() : null;
      setState(() {
        _isUploading = true;
        _uploadStatusText = result.files.length > 1
            ? 'Mengirim 1/${result.files.length}...'
            : 'Mengirim foto...';
      });
      for (var i = 0; i < result.files.length; i++) {
        if (!mounted) return;
        if (result.files.length > 1) {
          setState(
            () => _uploadStatusText =
                'Mengirim ${i + 1}/${result.files.length}...',
          );
        }
        await _dispatchMedia(
          result.files[i],
          MessageType.image,
          caption: i == 0 ? result.caption : null,
          isViewOnce: result.files.length == 1 ? result.isViewOnce : false,
          albumId: albumId,
          preSanitized: true,
        );
      }
    } on MediaSanitizationException catch (e) {
      if (mounted) {
        MekaarSnackbar.error(context, e.message);
      }
    } catch (_) {
    } finally {
      if (mounted) {
        setState(() {
          _isUploading = false;
          _uploadStatusText = null;
        });
      }
    }
  }

  Future<void> _pickDocument() async {
    if (widget.onSendMedia == null) return;
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.any,
        allowMultiple: true,
      );

      if (result == null || result.files.isEmpty) return;

      final draftItems = <DocumentDraftItem>[];
      for (final picked in result.files) {
        final pickedPath = picked.path;
        if (pickedPath == null) continue;
        final file = File(pickedPath);
        if (!await file.exists()) continue;
        final fileSize = await file.length();
        draftItems.add(
          DocumentDraftItem(
            file: file,
            fileName: picked.name,
            fileSize: fileSize,
          ),
        );
      }

      if (draftItems.isEmpty || !mounted) return;

      final validated = MediaAttachmentLimits.validateBatch<DocumentDraftItem>(
        items: draftItems,
        sizeOf: (d) => d.fileSize,
        nameOf: (d) => d.fileName,
        maxItems: MediaAttachmentLimits.maxDocumentsPerBatch,
      );
      if (validated.warnings.isNotEmpty && mounted) {
        MekaarSnackbar.warning(context, validated.warnings.first);
      }
      if (validated.accepted.isEmpty || !mounted) return;

      // Buka lembar pratinjau dokumen (tunggal atau jamak) sebelum dikirim
      final sendResult = await Navigator.of(context).push<DocumentSendResult>(
        MaterialPageRoute(
          builder: (ctx) => DocumentSendPreviewSheet.multi(
            documents: validated.accepted,
            replyMessage: widget.replyMessage,
            onCancelReply: widget.onCancelReply,
            roomThemeSpec: widget.roomThemeSpec,
          ),
        ),
      );

      if (sendResult == null || !mounted) return;

      setState(() {
        _isUploading = true;
        _uploadStatusText = sendResult.items.length > 1
            ? 'Mengirim berkas 1/${sendResult.items.length}...'
            : 'Mengirim berkas...';
      });
      for (var i = 0; i < sendResult.items.length; i++) {
        if (!mounted) return;
        if (sendResult.items.length > 1) {
          setState(
            () => _uploadStatusText =
                'Mengirim berkas ${i + 1}/${sendResult.items.length}...',
          );
        }
        final item = sendResult.items[i];
        final cap = i == 0 ? sendResult.caption : null;
        if (sendResult.sendVisualAsMedia && item.isConvertibleImage) {
          await widget.onSendMedia!(
            item.file,
            MessageType.image,
            caption: cap,
          );
        } else if (sendResult.sendVisualAsMedia && item.isConvertibleVideo) {
          await widget.onSendMedia!(
            item.file,
            MessageType.video,
            caption: cap,
          );
        } else {
          await widget.onSendMedia!(
            item.file,
            MessageType.file,
            caption: cap,
          );
        }
      }
    } on MediaSanitizationException catch (e) {
      if (mounted) {
        MekaarSnackbar.error(context, e.message);
      }
    } catch (e) {
      if (mounted) {
        MekaarSnackbar.error(context, 'Gagal memilih berkas: $e');
      }
    } finally {
      if (mounted) {
        setState(() {
          _isUploading = false;
          _uploadStatusText = null;
        });
      }
    }
  }

  Future<void> _openUnifiedCamera() async {
    if (widget.onSendMedia == null) return;
    HapticService.trigger(MekaarHapticIntent.selection);

    final result = await Navigator.of(context).push<CameraCaptureResult>(
      MaterialPageRoute(builder: (_) => const UnifiedCameraScreen()),
    );

    if (result == null || !mounted) return;

    if (result.isVideo) {
      await _dispatchMedia(
        result.file,
        MessageType.video,
        preSanitized: false,
      );
    } else {
      setState(() => _isUploading = true);
      try {
        final compressed = await MediaCompressor.compressImage(result.file);
        if (!mounted) return;
        setState(() => _isUploading = false);

        final previewResult = await Navigator.of(context).push<ImageSendResult>(
          MaterialPageRoute(
            builder: (_) => ImageSendPreviewSheet(
              imageFile: compressed,
              replyMessage: widget.replyMessage,
              onCancelReply: widget.onCancelReply,
              roomThemeSpec: widget.roomThemeSpec,
            ),
          ),
        );

        if (previewResult == null || !mounted) return;

        setState(() => _isUploading = true);
        await _dispatchMedia(
          previewResult.file,
          MessageType.image,
          caption: previewResult.caption,
          isViewOnce: previewResult.isViewOnce,
          preSanitized: true,
        );
      } on MediaSanitizationException catch (e) {
        if (mounted) {
          MekaarSnackbar.error(context, e.message);
        }
      } catch (_) {
        if (mounted) {
          MekaarSnackbar.error(context, MediaCompressor.sanitizationFailedMessage);
        }
      } finally {
        if (mounted) setState(() => _isUploading = false);
      }
    }
  }

  void _showAttachmentSheet() {
    HapticService.trigger(MekaarHapticIntent.selection);
    MekaarBottomSheet.show(
      context: context,
      showDragHandle: true,
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _attachItem(
            ctx,
            step: 0,
            icon: SolarIconsOutline.documentText,
            label: 'Dokumen / Berkas',
            color: AppColors.blue,
            onTap: () {
              Navigator.pop(ctx);
              _pickDocument();
            },
          ),
          _attachItem(
            ctx,
            step: 1,
            icon: SolarIconsOutline.gallery,
            label: 'Pilih dari Galeri',
            color: MekaarColors.info,
            onTap: () {
              Navigator.pop(ctx);
              _pickMediaFromGallery();
            },
          ),
          if (_quickActionMode == QuickActionMode.mic)
            _attachItem(
              ctx,
              step: 2,
              icon: SolarIconsOutline.camera,
              label: 'Buka Kamera',
              color: MekaarColors.guardianTeal,
              onTap: () {
                Navigator.pop(ctx);
                _openUnifiedCamera();
              },
            )
          else
            _attachItem(
              ctx,
              step: 2,
              icon: SolarIconsOutline.microphone,
              label: 'Rekam Suara',
              color: MekaarColors.sosRed,
              onTap: () {
                Navigator.pop(ctx);
                _startRecording();
              },
            ),
          _attachItem(
            ctx,
            step: 3,
            icon: SolarIconsOutline.mapPoint,
            label: 'Lokasi',
            color: AppColors.blue,
            onTap: () {
              Navigator.pop(ctx);
              if (widget.chatId != null && widget.chatId!.isNotEmpty) {
                ChatLocationPickerSheet.show(
                  context: context,
                  chatId: widget.chatId!,
                  onSendLocation: widget.onSendLocation,
                  onShareLiveLocation: widget.onShareLiveLocation,
                );
              } else {
                widget.onSendLocation?.call();
              }
            },
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 4),
            child: Text(
              MediaAttachmentLimits.attachmentSheetFootnote,
              textAlign: TextAlign.center,
              style: MekaarTypography.caption.copyWith(
                color: MekaarColors.textMutedOf(ctx),
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          const SizedBox(height: 16),
        ],
      ),
    );
  }

  Widget _attachItem(
    BuildContext ctx, {
    required IconData icon,
    required String label,
    required Color color,
    required VoidCallback onTap,
    int step = 0,
  }) {
    // Entrance staggered via AnimatedAppear — token motion + reduced motion.
    return AnimatedAppear(
      delay: MekaarMotion.staggerStep * step,
      child: Material(
        color: Colors.transparent,
        child: ListTile(
          leading: Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.12),
              shape: BoxShape.circle,
            ),
            child: Icon(icon, color: color, size: 20),
          ),
          title: Text(
            label,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w500,
              color: MekaarColors.textPrimaryOf(context),
            ),
          ),
          onTap: onTap,
        ),
      ),
    );
  }

  void _toggleEmojiPicker() {
    if (_showEmojiPicker) {
      closeEmojiPicker();
      _effectiveFocusNode.requestFocus();
    } else {
      _effectiveFocusNode.unfocus();
      SystemChannels.textInput.invokeMethod('TextInput.hide');
      setState(() => _showEmojiPicker = true);
      widget.onEmojiPanelVisibilityChanged?.call(true);
    }
  }

  /// Tab panel aktif: null = emoji standar; string = slug pack terpasang.
  String? _activeEmojiPack;

  Widget _buildEmojiPickerPanel() {
    final installed = ref.watch(installedPacksProvider);
    final catalog = ref.watch(emojiCatalogProvider);

    final packs = catalog.valueOrNull == null
        ? const <EmojiPack>[]
        : (catalog.valueOrNull!)
              .where((p) => installed.isInstalled(p.slug))
              .toList();
    // Jaga tab aktif tetap valid.
    if (_activeEmojiPack != null &&
        !packs.any((p) => p.slug == _activeEmojiPack)) {
      _activeEmojiPack = null;
    }
    final activePack = packs
        .where((p) => p.slug == _activeEmojiPack)
        .cast<EmojiPack?>()
        .firstOrNull;

    return Container(
      height: 300,
      decoration: const BoxDecoration(
        color: Colors.transparent,
      ),
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        children: [
          // ──── Tab strip: Standar | pack terpasang... | Toko ────
          SizedBox(
            height: MekaarSizes.touchTargetMin,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: MekaarSpacing.md),
              children: [
                _emojiTabChip(
                  label: 'Standar',
                  selected: _activeEmojiPack == null,
                  onTap: () => setState(() => _activeEmojiPack = null),
                ),
                for (final pack in packs)
                  _emojiTabChip(
                    label: pack.name,
                    coverUrl: pack.coverUrl,
                    selected: _activeEmojiPack == pack.slug,
                    onTap: () => setState(() => _activeEmojiPack = pack.slug),
                  ),
                IconButton(
                  tooltip: 'Toko Emoji',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: MekaarSizes.touchTargetMin,
                    minHeight: MekaarSizes.touchTargetMin,
                  ),
                  splashRadius: 24,
                  icon: Icon(
                    SolarIconsOutline.bagSmile,
                    size: 22,
                    color: MekaarColors.textSecondaryOf(context),
                  ),
                  onPressed: () {
                    HapticService.trigger(MekaarHapticIntent.selection);
                    Navigator.pushNamed(context, AppRoutes.emojiStore);
                  },
                ),
              ],
            ),
          ),
          Divider(
            height: 1,
            color: MekaarColors.textMutedOf(context).withValues(alpha: 0.12),
          ),
          if (_activeEmojiPack == null) ...[
            _buildStandardEmojiCategoryBar(),
            Divider(
              height: 1,
              color: MekaarColors.textMutedOf(context).withValues(alpha: 0.12),
            ),
          ],
          // ──── Konten grid ────
          Expanded(
            child: activePack != null
                ? _buildPackGrid(activePack, installed)
                : SingleChildScrollView(
                    physics: const BouncingScrollPhysics(),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 8,
                    ),
                    child: _buildStandardEmojiGrid(),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _emojiTabChip({
    required String label,
    String? coverUrl,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.only(right: MekaarSpacing.sm),
      child: Semantics(
        button: true,
        selected: selected,
        excludeSemantics: true,
        label: label,
        onTap: onTap,
        child: MekaarFocusable(
          borderRadius: BorderRadius.circular(MekaarRadius.pill),
          onActivate: onTap,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
            child: Center(
              widthFactor: 1.0,
              heightFactor: 1.0,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                constraints: const BoxConstraints(minHeight: 32),
                decoration: BoxDecoration(
                  color: selected
                      ? MekaarColors.navActiveInkOf(context).withValues(alpha: 0.12)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(MekaarRadius.pill),
                  border: Border.all(
                    color: selected
                        ? MekaarColors.navActiveInkOf(context)
                        : MekaarColors.borderOf(context),
                  ),
                ),
                alignment: Alignment.center,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (coverUrl != null) ...[
                      ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: Image.network(
                          coverUrl,
                          width: 18,
                          height: 18,
                          fit: BoxFit.cover,
                          errorBuilder: (_, _, _) => Icon(
                            SolarIconsBold.stickerSmileCircle,
                            size: 16,
                            color: MekaarColors.textSecondaryOf(context),
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                    ],
                    Text(
                      label,
                      style: MekaarTypography.labelMD.copyWith(
                        fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                        color: selected
                            ? MekaarColors.navActiveInkOf(context)
                            : MekaarColors.textSecondaryOf(context),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        ),
      ),
    );
  }

  void _scrollToCategory(String key) {
    HapticService.trigger(MekaarHapticIntent.selection);
    final targetKey = _standardEmojiCategoryKeys[key];
    if (targetKey?.currentContext != null) {
      Scrollable.ensureVisible(
        targetKey!.currentContext!,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOutCubic,
        alignment: 0.0,
      );
    }
  }

  Widget _buildStandardEmojiCategoryBar() {
    return SizedBox(
      height: MekaarSizes.touchTargetMin,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: MekaarSpacing.md),
        children: [
          if (_recentEmojis.isNotEmpty)
            IconButton(
              icon: const Icon(SolarIconsOutline.history, size: 18),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(
                minWidth: MekaarSizes.touchTargetMin,
                minHeight: MekaarSizes.touchTargetMin,
              ),
              splashRadius: 24,
              color: MekaarColors.textMutedOf(context),
              tooltip: 'Sering Digunakan',
              onPressed: () => _scrollToCategory('recent'),
            ),
          for (final cat in StandardEmojiData.categories)
            IconButton(
              icon: Icon(cat.icon, size: 18),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(
                minWidth: MekaarSizes.touchTargetMin,
                minHeight: MekaarSizes.touchTargetMin,
              ),
              splashRadius: 24,
              color: MekaarColors.textSecondaryOf(context),
              tooltip: cat.title,
              onPressed: () => _scrollToCategory(cat.key),
            ),
        ],
      ),
    );
  }

  Widget _buildStandardEmojiGrid() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_recentEmojis.isNotEmpty) ...[
          Container(
            key: _standardEmojiCategoryKeys.putIfAbsent(
              'recent',
              () => GlobalKey(),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 8, bottom: 6),
                  child: const Text(
                    'Sering Digunakan',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                      color: AppColors.blue,
                    ),
                  ),
                ),
                Wrap(
                  spacing: 2,
                  runSpacing: 2,
                  children: _recentEmojis.map((emoji) {
                    void insertEmoji() {
                      HapticService.trigger(MekaarHapticIntent.selection);
                      _saveRecentEmoji(emoji);
                      _insertAtCursor(emoji);
                    }

                    return Semantics(
                      button: true,
                      excludeSemantics: true,
                      label: 'Sisipkan emoji $emoji',
                      onTap: insertEmoji,
                      child: MekaarFocusable(
                        borderRadius: BorderRadius.circular(10),
                        onActivate: insertEmoji,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: insertEmoji,
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(
                              minWidth: 48,
                              minHeight: 48,
                            ),
                            child: Center(
                              widthFactor: 1.0,
                              heightFactor: 1.0,
                              child: Text(
                                emoji,
                                style: const TextStyle(fontSize: 26),
                              ),
                            ),
                          ),
                        ),
                      ),
                    );
                  }).toList(),
                ),
                const SizedBox(height: 12),
              ],
            ),
          ),
        ],
        for (final category in StandardEmojiData.categories)
          Container(
            key: _standardEmojiCategoryKeys.putIfAbsent(
              category.key,
              () => GlobalKey(),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 10, bottom: 6),
                  child: Text(
                    category.title,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                      color: MekaarColors.textMutedOf(context),
                    ),
                  ),
                ),
                Wrap(
                  spacing: 2,
                  runSpacing: 2,
                  children: category.emojis.map((emoji) {
                    void insertEmoji() {
                      HapticService.trigger(MekaarHapticIntent.selection);
                      _saveRecentEmoji(emoji);
                      _insertAtCursor(emoji);
                    }

                    return Semantics(
                      button: true,
                      excludeSemantics: true,
                      label: 'Sisipkan emoji $emoji',
                      onTap: insertEmoji,
                      child: MekaarFocusable(
                        borderRadius: BorderRadius.circular(10),
                        onActivate: insertEmoji,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: insertEmoji,
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(
                              minWidth: 48,
                              minHeight: 48,
                            ),
                            child: Center(
                              widthFactor: 1.0,
                              heightFactor: 1.0,
                              child: Text(
                                emoji,
                                style: const TextStyle(fontSize: 26),
                              ),
                            ),
                          ),
                        ),
                      ),
                    );
                  }).toList(),
                ),
                const SizedBox(height: 12),
              ],
            ),
          ),
      ],
    );
  }

  /// Grid item pack terpasang — membaca file dari disk (luring).
  Widget _buildPackGrid(EmojiPack pack, InstalledPacksState installed) {
    final service = ref.read(emojiPackServiceProvider);
    final items = ref.read(emojiCatalogProvider.notifier).itemsOf(pack.slug);
    final downloading = installed.downloading[pack.slug];

    if (downloading != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Mengunduh ${pack.name}...',
              style: MekaarTypography.bodySM.copyWith(
                color: MekaarColors.textSecondaryOf(context),
              ),
            ),
            const SizedBox(height: MekaarSpacing.sm),
            SizedBox(
              width: 160,
              child: LinearProgressIndicator(value: downloading, minHeight: 4),
            ),
          ],
        ),
      );
    }
    if (items.isEmpty) {
      return Center(
        child: Text(
          'Item pack belum tersedia.',
          style: MekaarTypography.bodySM.copyWith(
            color: MekaarColors.textMutedOf(context),
          ),
        ),
      );
    }

    return GridView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 72,
        mainAxisSpacing: MekaarSpacing.sm,
        crossAxisSpacing: MekaarSpacing.sm,
      ),
      itemCount: items.length,
      itemBuilder: (context, index) {
        final item = items[index];
        Future<void> insertCustomEmoji() async {
          HapticService.trigger(MekaarHapticIntent.selection);
          final file = await service.resolveLocalFile(item.shortcode);
          if (!mounted) return;
          if (file == null) {
            // File lokal hilang (mis. dibersihkan OS): minta unduh ulang.
            await ref
                .read(installedPacksProvider.notifier)
                .install(pack.slug);
            return;
          }
          _insertAtCursor(':${item.shortcode}:');
        }

        return Semantics(
          button: true,
          excludeSemantics: true,
          label: 'Sisipkan stiker ${item.shortcode}',
          onTap: insertCustomEmoji,
          child: MekaarFocusable(
            borderRadius: BorderRadius.circular(10),
            onActivate: insertCustomEmoji,
            child: GestureDetector(
              onTap: insertCustomEmoji,
              child: FutureBuilder<File?>(
                future: service.resolveLocalFile(item.shortcode),
                builder: (context, snap) {
                  final file = snap.data;
                  if (file == null) {
                    return ColoredBox(
                      color: MekaarColors.surface2Of(context),
                      child: Icon(
                        SolarIconsBold.stickerSmileCircle,
                        size: 22,
                        color: MekaarColors.textMutedOf(context),
                      ),
                    );
                  }
                  return Image.file(file, fit: BoxFit.contain);
                },
              ),
            ),
          ),
        );
      },
    );
  }

  /// Sisipkan teks pada posisi kursor controller.
  void _insertAtCursor(String token) {
    final text = widget.controller.text;
    final selection = widget.controller.selection;
    final newText = selection.isValid
        ? text.replaceRange(selection.start, selection.end, token)
        : text + token;
    widget.controller.text = newText;
    widget.controller.selection = TextSelection.collapsed(
      offset:
          (selection.isValid ? selection.start : text.length) + token.length,
    );
  }

  Future<void> _handleKeyboardContentInserted(
    KeyboardInsertedContent content,
  ) async {
    if (!widget.enabled ||
        (widget.onSendMedia == null && widget.onSendMediaWithMeta == null)) {
      return;
    }

    try {
      setState(() => _isUploading = true);
      HapticService.trigger(MekaarHapticIntent.selection);

      Uint8List? bytes = content.data;
      if (bytes == null || bytes.isEmpty) {
        final uri = Uri.parse(content.uri);
        if (uri.scheme == 'file') {
          bytes = await File(uri.toFilePath()).readAsBytes();
        } else if (uri.scheme == 'http' || uri.scheme == 'https') {
          final request = await HttpClient().getUrl(uri);
          final response = await request.close();
          bytes = await consolidateHttpClientResponseBytes(response);
        }
      }

      if (bytes == null || bytes.isEmpty) {
        if (mounted) {
          MekaarSnackbar.error(
            context,
            'Gagal membaca stiker/GIF dari keyboard.',
          );
        }
        return;
      }

      final mime = content.mimeType.toLowerCase();
      final tempDir = await getTemporaryDirectory();
      final stamp = DateTime.now().millisecondsSinceEpoch;

      if (MediaMetadataStripper.isJpeg(bytes) ||
          mime.contains('jpeg') ||
          mime.contains('jpg')) {
        final strippedJpeg = MediaMetadataStripper.stripJpeg(bytes);
        final rawTemp = File('${tempDir.path}/kb_photo_$stamp.jpg');
        await rawTemp.writeAsBytes(strippedJpeg);
        final sanitizedFile = await MediaCompressor.compressImage(
          rawTemp,
          shredOriginal: true,
        );
        await _dispatchMedia(
          sanitizedFile,
          MessageType.image,
          isViewOnce: false,
          preSanitized: true,
        );
        return;
      }

      final sanitized = MediaMetadataStripper.stripKeyboardMedia(bytes);
      final isGif = MediaMetadataStripper.isGif(bytes) || mime.contains('gif');
      final isWebp =
          MediaMetadataStripper.isWebp(bytes) || mime.contains('webp');
      final ext = isGif ? 'gif' : (isWebp ? 'webp' : 'png');
      final kind = isGif ? 'gif' : 'sticker';

      final tempFile = File('${tempDir.path}/gboard_$stamp.$ext');
      await tempFile.writeAsBytes(sanitized);

      await _dispatchMedia(
        tempFile,
        MessageType.image,
        isViewOnce: false,
        mediaKind: kind,
      );
    } on MediaSanitizationException catch (e) {
      if (mounted) {
        MekaarSnackbar.error(context, e.message);
      }
    } catch (e) {
      if (mounted) {
        MekaarSnackbar.error(
          context,
          'Gagal mengirim stiker/GIF: ${ErrorResolver.resolve(e)}',
        );
      }
    } finally {
      if (mounted) setState(() => _isUploading = false);
    }
  }

  List<GroupMentionCandidate> _filteredMentionCandidates() {
    final query = _activeMentionQuery;
    if (query == null ||
        widget.mentionCandidates.isEmpty ||
        _isVoiceSessionActive ||
        _isUploading) {
      return const [];
    }
    final normalized = query.trim().toLowerCase();
    if (normalized.isEmpty) {
      return widget.mentionCandidates;
    }
    return widget.mentionCandidates.where((candidate) {
      return candidate.username.toLowerCase().contains(normalized) ||
          candidate.displayName.toLowerCase().contains(normalized) ||
          candidate.effectiveHandle.toLowerCase().contains(normalized);
    }).toList();
  }

  void _selectMentionCandidate(GroupMentionCandidate candidate) {
    widget.controller.value = ChatTextFormatter.applyMention(
      widget.controller.value,
      candidate.effectiveHandle,
    );
    if (mounted) {
      setState(() => _activeMentionQuery = null);
    }
  }

  Widget _buildFormatContextMenu(
    BuildContext context,
    EditableTextState editableTextState,
  ) {
    final buttonItems = List<ContextMenuButtonItem>.from(
      editableTextState.contextMenuButtonItems,
    );
    final selection = editableTextState.textEditingValue.selection;
    if (selection.isValid && !selection.isCollapsed) {
      const formatActions = <({String label, String marker})>[
        (label: 'Tebal', marker: '*'),
        (label: 'Miring', marker: '_'),
        (label: 'Coret', marker: '~'),
        (label: 'Monospace', marker: '`'),
      ];
      for (final action in formatActions) {
        buttonItems.add(
          ContextMenuButtonItem(
            label: action.label,
            onPressed: () {
              widget.controller.value = ChatTextFormatter.wrapSelection(
                widget.controller.value,
                action.marker,
              );
              editableTextState.hideToolbar();
            },
          ),
        );
      }
    }
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: editableTextState.contextMenuAnchors,
      buttonItems: buttonItems,
    );
  }

  Widget _buildMentionAutocompletePanel(
    BuildContext context,
    List<GroupMentionCandidate> candidates,
    Color primaryAccent,
    BoxBorder? glassBorder,
    Color? glassBg,
  ) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: MekaarGlassBlurContainer(
        key: const ValueKey('mention_autocomplete_panel'),
        isFloating: true,
        borderRadius: BorderRadius.circular(16),
        border: glassBorder,
        customColor: glassBg,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 180),
          child: ListView.separated(
            shrinkWrap: true,
            padding: const EdgeInsets.symmetric(vertical: 4),
            itemCount: candidates.length,
            separatorBuilder: (_, _) => Divider(
              height: 1,
              color: MekaarColors.borderOf(context).withValues(alpha: 0.4),
            ),
            itemBuilder: (ctx, index) {
              final candidate = candidates[index];
              final initial = candidate.displayName.isNotEmpty
                  ? candidate.displayName[0].toUpperCase()
                  : '@';
              return InkWell(
                key: ValueKey('mention_candidate_${candidate.id}'),
                onTap: () => _selectMentionCandidate(candidate),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  child: Row(
                    children: [
                      CircleAvatar(
                        radius: 15,
                        backgroundColor: primaryAccent.withValues(alpha: 0.14),
                        foregroundImage:
                            candidate.avatarUrl != null &&
                                candidate.avatarUrl!.isNotEmpty
                            ? NetworkImage(candidate.avatarUrl!)
                            : null,
                        onForegroundImageError:
                            candidate.avatarUrl != null &&
                                candidate.avatarUrl!.isNotEmpty
                            ? (_, _) {}
                            : null,
                        child: Text(
                          initial,
                          style: TextStyle(
                            color: primaryAccent,
                            fontWeight: FontWeight.w700,
                            fontSize: 12,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          candidate.displayName,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: MekaarColors.textPrimaryOf(ctx),
                            fontWeight: FontWeight.w600,
                            fontSize: 13,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '@${candidate.effectiveHandle}',
                        style: TextStyle(
                          color: MekaarColors.textMutedOf(ctx),
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildVoiceSessionBar(
    BuildContext context,
    Color primaryAccent,
    BoxBorder? glassBorder,
    Color? glassBg, {
    bool isMecha = false,
  }) {
    if (_voicePhase == _VoiceRecordingPhase.preview) {
      final totalSecs = _previewTotalDuration.inSeconds > 0
          ? _previewTotalDuration.inSeconds
          : _recordDuration;
      final progress = totalSecs > 0
          ? (_previewPosition.inMilliseconds / (totalSecs * 1000)).clamp(
              0.0,
              1.0,
            )
          : 0.0;

      final previewRow = Row(
          children: [
            IconButton(
              key: const ValueKey('voice_preview_discard_btn'),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(
                width: MekaarSizes.touchTargetMin,
                height: MekaarSizes.touchTargetMin,
              ),
              icon: const Icon(
                SolarIconsOutline.trashBinMinimalistic,
                color: MekaarColors.sosRed,
                size: 20,
              ),
              onPressed: _discardVoiceRecording,
              tooltip: 'Hapus rekaman',
            ),
            IconButton(
              key: const ValueKey('voice_preview_play_btn'),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(
                width: MekaarSizes.touchTargetMin,
                height: MekaarSizes.touchTargetMin,
              ),
              icon: Icon(
                _isPreviewPlaying ? MekaarIcons.pause : MekaarIcons.play,
                color: primaryAccent,
                size: 20,
              ),
              onPressed: _togglePreviewPlayback,
              tooltip: _isPreviewPlaying ? 'Jeda pratinjau' : 'Putar pratinjau',
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    LinearProgressIndicator(
                      value: progress,
                      minHeight: 3,
                      backgroundColor: MekaarColors.borderOf(context),
                      color: primaryAccent,
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '${_formatDuration(_previewPosition.inSeconds)} / ${_formatDuration(totalSecs)}',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: MekaarColors.textSecondaryOf(context),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 4),
            Semantics(
              button: true,
              excludeSemantics: true,
              label: 'Kirim pesan suara',
              onTap: _sendVoicePreview,
              child: Tooltip(
                message: 'Kirim pesan suara',
                child: PressableScale(
                  key: const ValueKey('voice_preview_send_btn'),
                  onTap: _sendVoicePreview,
                  child: Container(
                    width: MekaarSizes.touchTargetMin,
                    height: MekaarSizes.touchTargetMin,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: primaryAccent,
                    ),
                    child: const Icon(
                      SolarIconsOutline.plain,
                      color: Colors.white,
                      size: 20,
                    ),
                  ),
                ),
              ),
            ),
          ],
        );

      return isMecha
          ? MechaComposerFrame(
              key: const ValueKey('voice_preview_bar'),
              constraints: const BoxConstraints(
                minHeight: 48 + MechaThemeTokens.composerGlassInset * 2,
              ),
              child: MekaarGlassBlurContainer(
                isFloating: true,
                constraints: const BoxConstraints(minHeight: 48),
                borderRadius: BorderRadius.zero,
                padding: const EdgeInsets.symmetric(horizontal: 6),
                customColor: glassBg,
                child: previewRow,
              ),
            )
          : MekaarGlassBlurContainer(
              key: const ValueKey('voice_preview_bar'),
              isFloating: true,
              constraints: const BoxConstraints(minHeight: 48),
              borderRadius: BorderRadius.circular(24),
              padding: const EdgeInsets.symmetric(horizontal: 6),
              border: glassBorder,
              customColor: glassBg,
              child: previewRow,
            );
    }

    final isPaused = _voicePhase == _VoiceRecordingPhase.paused;
    final isSwipingToCancel = _recordingSwipeOffset.abs() > 60;

    final recordingGesture = GestureDetector(
        onHorizontalDragUpdate: (details) {
          setState(() => _recordingSwipeOffset += details.delta.dx);
        },
        onHorizontalDragEnd: (_) {
          if (_recordingSwipeOffset.abs() > _recordingSwipeThreshold) {
            _discardVoiceRecording();
          }
          setState(() => _recordingSwipeOffset = 0);
        },
        child: Row(
          children: [
            IconButton(
              key: const ValueKey('voice_discard_btn'),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(
                width: MekaarSizes.touchTargetMin,
                height: MekaarSizes.touchTargetMin,
              ),
              icon: const Icon(
                SolarIconsOutline.trashBinMinimalistic,
                color: MekaarColors.sosRed,
                size: 20,
              ),
              onPressed: _discardVoiceRecording,
              tooltip: 'Batal Rekam',
            ),
            Expanded(
              child: Row(
                children: [
                  if (isSwipingToCancel)
                    const Icon(
                      SolarIconsOutline.trashBinMinimalistic,
                      color: MekaarColors.sosRed,
                      size: 16,
                    )
                  else if (isPaused)
                    const Icon(
                      MekaarIcons.pause,
                      color: MekaarColors.warnAmber,
                      size: 16,
                    )
                  else
                    const _BlinkingDot(),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      isSwipingToCancel
                          ? 'Geser untuk batal'
                          : (isPaused
                                ? 'Dijeda ${_formatDuration(_recordDuration)}'
                                : 'Merekam... ${_formatDuration(_recordDuration)}'),
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        color: isSwipingToCancel
                            ? MekaarColors.sosRed
                            : MekaarColors.textSecondaryOf(context),
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              key: ValueKey(isPaused ? 'voice_resume_btn' : 'voice_pause_btn'),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(
                width: MekaarSizes.touchTargetMin,
                height: MekaarSizes.touchTargetMin,
              ),
              icon: Icon(
                isPaused ? MekaarIcons.play : MekaarIcons.pause,
                color: primaryAccent,
                size: 20,
              ),
              onPressed: isPaused ? _resumeRecording : _pauseRecording,
              tooltip: isPaused ? 'Lanjut rekam' : 'Jeda rekam',
            ),
            const SizedBox(width: 2),
            PressableScale(
              key: const ValueKey('voice_stop_preview_btn'),
              onTap: _stopForPreview,
              child: Container(
                width: MekaarSizes.touchTargetMin,
                height: MekaarSizes.touchTargetMin,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: primaryAccent,
                ),
                child: const Icon(
                  SolarIconsOutline.checkCircle,
                  color: Colors.white,
                  size: 20,
                ),
              ),
            ),
          ],
        ),
      );

    return isMecha
        ? MechaComposerFrame(
            key: const ValueKey('voice_recording_bar'),
            height: 48 + MechaThemeTokens.composerGlassInset * 2,
            child: MekaarGlassBlurContainer(
              isFloating: true,
              height: 48,
              borderRadius: BorderRadius.zero,
              padding: const EdgeInsets.symmetric(horizontal: 6),
              customColor: glassBg,
              child: recordingGesture,
            ),
          )
        : MekaarGlassBlurContainer(
            key: const ValueKey('voice_recording_bar'),
            isFloating: true,
            height: 48,
            borderRadius: BorderRadius.circular(24),
            padding: const EdgeInsets.symmetric(horizontal: 6),
            border: glassBorder,
            customColor: glassBg,
            child: recordingGesture,
          );
  }

  @override
  Widget build(BuildContext context) {
    final primaryAccent =
        widget.roomThemeSpec?.primaryAccentColor ??
        MekaarColors.primaryOf(context);
    final secondaryAccent =
        widget.roomThemeSpec?.secondaryAccentColor ??
        MekaarColors.frostedSecondaryInkOf(context);
    final glassBorder = widget.roomThemeSpec?.glassBorder;
    final glassBg = widget.roomThemeSpec?.glassBackgroundColor;
    final chatPref =
        ref.watch(chatThemeProvider).valueOrNull ?? const ChatThemePreference();
    final isComic =
        widget.roomThemeSpec?.isComic ??
        ChatPresetResolver.isComicPreference(chatPref);
    final isMecha =
        widget.roomThemeSpec?.isMecha ??
        ChatPresetResolver.isMechaPreference(chatPref);
    final isPixel =
        widget.roomThemeSpec?.isPixel ??
        ChatPresetResolver.isPixelPreference(chatPref);
    final isNeuro =
        widget.roomThemeSpec?.isNeuro ??
        ChatPresetResolver.isNeuroPreference(chatPref);
    final isCandy =
        widget.roomThemeSpec?.isCandy ??
        ChatPresetResolver.isCandyPreference(chatPref);
    final isEco =
        widget.roomThemeSpec?.isEco ??
        ChatPresetResolver.isEcoPreference(chatPref);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final pixelBorderColor =
        isDark ? PixelThemeTokens.peach : PixelThemeTokens.plum;
    final pixelInputBg =
        isDark ? PixelThemeTokens.plumMid : PixelThemeTokens.cream;
    final pixelIconColor =
        isDark ? PixelThemeTokens.peach : PixelThemeTokens.plum;
    final pixelTextColor =
        isDark ? PixelThemeTokens.cream : PixelThemeTokens.plum;
    final pixelHintColor = isDark
        ? PixelThemeTokens.peach.withValues(alpha: 0.65)
        : PixelThemeTokens.subtitleLight;
    final mechaGlassBg = isDark
        ? MechaThemeTokens.composerGlassDark
        : MechaThemeTokens.composerGlassLight;
    final mechaInputTextColor = isDark
        ? MechaThemeTokens.incomingDarkText
        : MechaThemeTokens.navyText;
    final mechaMutedIconColor = isDark
        ? MechaThemeTokens.slateSoft
        : MechaThemeTokens.slateMuted;
    final comicPalette = isComic ? MekaarComicPalette.of(context) : null;
    final activeFontFamily = ChatThemePreference.defaultFontForPreset(
      chatPref.preset,
    );
    const effectiveFontSize = 16.0;
    final mentionMatches = _filteredMentionCandidates();

    final inputRow = Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        if (!_isEditMode)
          IconButton(
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(
              width: MekaarSizes.touchTargetMin,
              height: MekaarSizes.touchTargetMin,
            ),
            icon: AnimatedSwitcher(
              duration: context.motion(MekaarMotion.fast),
              transitionBuilder: (child, animation) => ScaleTransition(
                scale: animation,
                child: child,
              ),
              child: Icon(
                _showEmojiPicker ? MekaarIcons.keyboard : MekaarIcons.smile,
                key: ValueKey<bool>(_showEmojiPicker),
                color: _showEmojiPicker
                    ? primaryAccent
                    : (isMecha
                          ? mechaMutedIconColor
                          : isPixel
                          ? pixelIconColor
                          : isNeuro
                          ? NeuroThemeTokens.subtitle(isDark: isDark)
                          : isCandy
                          ? CandyThemeTokens.accentText(isDark: isDark)
                          : isEco
                          ? EcoThemeTokens.accentGraphic(isDark: isDark)
                          : secondaryAccent),
                size: 22,
              ),
            ),
            onPressed: widget.enabled ? _toggleEmojiPicker : null,
            tooltip: _showEmojiPicker ? 'Keyboard' : 'Emoji',
          ),
        Expanded(
          child: TextField(
            key: const ValueKey('chat_composer_text_field'),
            controller: widget.controller,
            focusNode: _effectiveFocusNode,
            enabled: widget.enabled,
            keyboardType: TextInputType.multiline,
            textInputAction: TextInputAction.newline,
            minLines: 1,
            maxLines: 5,
            textCapitalization: TextCapitalization.sentences,
            textAlignVertical: TextAlignVertical.center,
            contentInsertionConfiguration: ContentInsertionConfiguration(
              allowedMimeTypes: const <String>[
                'image/gif',
                'image/png',
                'image/jpeg',
                'image/webp',
              ],
              onContentInserted: _handleKeyboardContentInserted,
            ),
            decoration: InputDecoration(
              hintText: !widget.enabled
                  ? 'Menyiapkan enkripsi...'
                  : (_isEditMode ? 'Edit pesan...' : 'Ketik pesan...'),
              hintStyle: GoogleFonts.getFont(
                activeFontFamily,
                fontSize: effectiveFontSize,
                height: 1.3,
                color: isComic
                    ? comicPalette!.incomingText.withValues(alpha: 0.55)
                    : isMecha
                    ? mechaMutedIconColor
                    : isPixel
                    ? pixelHintColor
                    : isNeuro
                    ? NeuroThemeTokens.subtitle(isDark: isDark)
                    : isCandy
                    ? (isDark
                          ? CandyThemeTokens.timestampInDark
                          : CandyThemeTokens.timestampInLight)
                    : isEco
                    ? EcoThemeTokens.subtitle(isDark: isDark)
                    : (widget.roomThemeSpec?.subtitleColor ??
                          MekaarColors.textMutedOf(context)),
              ),
              border: InputBorder.none,
              focusedBorder: InputBorder.none,
              enabledBorder: InputBorder.none,
              fillColor: Colors.transparent,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 6,
                vertical: 13.5,
              ),
              isDense: true,
            ),
            style: GoogleFonts.getFont(
              activeFontFamily,
              fontSize: effectiveFontSize,
              height: 1.3,
              color: isComic
                  ? comicPalette!.incomingText
                  : isMecha
                  ? mechaInputTextColor
                  : isPixel
                  ? pixelTextColor
                  : isNeuro
                  ? NeuroThemeTokens.textPrimary(isDark: isDark)
                  : isCandy
                  ? CandyThemeTokens.textPrimary(isDark: isDark)
                  : isEco
                  ? EcoThemeTokens.textPrimary(isDark: isDark)
                  : (widget.roomThemeSpec?.textColor ??
                        MekaarColors.textPrimaryOf(context)),
            ),
            onSubmitted: (_) => widget.enabled ? _handleSend() : null,
            onTap: closeEmojiPicker,
            contextMenuBuilder: _buildFormatContextMenu,
          ),
        ),
        if (!_isEditMode)
          IconButton(
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(
              width: MekaarSizes.touchTargetMin,
              height: MekaarSizes.touchTargetMin,
            ),
            icon: Icon(
              SolarIconsOutline.paperclip,
              color: isMecha
                  ? mechaMutedIconColor
                  : isPixel
                  ? pixelIconColor
                  : isNeuro
                  ? NeuroThemeTokens.subtitle(isDark: isDark)
                  : isCandy
                  ? CandyThemeTokens.accentText(isDark: isDark)
                  : isEco
                  ? EcoThemeTokens.accentGraphic(isDark: isDark)
                  : secondaryAccent,
              size: 22,
            ),
            onPressed: widget.enabled ? _showAttachmentSheet : null,
            tooltip: 'Lampiran',
          ),
      ],
    );

    return Padding(
      padding: const EdgeInsets.only(left: 8, right: 8, bottom: 8, top: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // ──── Floating E2EE Security Chip (Thumb-Zone Security Status) ────
          if (widget.e2eeStatus != null)
            E2eeSecurityChip(
              status: widget.e2eeStatus!,
              onRetry: widget.onRetryE2ee,
              onRestore: widget.onRestoreE2ee,
              autoDismissDelay: Duration.zero,
            ),
          // ──── Indikator Lawan Bicara Mengetik (Floating Docked di atas Composer) ────
          AnimatedSwitcher(
            duration: context.motion(MekaarMotion.normal),
            reverseDuration: context.motion(MekaarMotion.fast),
            transitionBuilder: (child, animation) {
              return FadeTransition(
                opacity: animation,
                child: SizeTransition(
                  sizeFactor: animation,
                  axisAlignment: -1.0,
                  child: child,
                ),
              );
            },
            child: widget.isOtherTyping
                ? Align(
                    key: const ValueKey('composer_typing_indicator_active'),
                    alignment: Alignment.centerLeft,
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: TypingIndicator(
                        dotColor: primaryAccent,
                        isComic: isComic,
                        isMecha: isMecha,
                        isPixel: isPixel,
                        isNeuro: isNeuro,
                        isCandy: isCandy,
                        isEco: isEco,
                      ),
                    ),
                  )
                : const SizedBox.shrink(
                    key: ValueKey('composer_typing_indicator_inactive'),
                  ),
          ),
          // Reply preview
          if (widget.replyMessage != null && !_isEditMode)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: isPixel
                  ? ClipPath(
                      key: const ValueKey('pixel_reply_preview'),
                      clipper: const _PixelSteppedBoxClipper(),
                      child: DecoratedBox(
                        decoration: const BoxDecoration(
                          color: PixelThemeTokens.sage,
                        ),
                        child: Padding(
                          padding: const EdgeInsets.all(2),
                          child: ClipPath(
                            clipper: const _PixelSteppedBoxClipper(),
                            child: DecoratedBox(
                              decoration: BoxDecoration(color: pixelInputBg),
                              child: _ReplyPreview(
                                message: widget.replyMessage!,
                                senderName: widget.replySenderName,
                                primaryAccent: primaryAccent,
                                isSquareStripe: true,
                                onCancel: widget.onCancelReply,
                              ),
                            ),
                          ),
                        ),
                      ),
                    )
                  : isComic
                  ? Container(
                      key: const ValueKey('comic_reply_preview'),
                      decoration: ComicPanelDecoration.panel(
                        backgroundColor: comicPalette!.incomingBg,
                        borderColor: comicPalette.mastheadBorder,
                        shadowColor: comicPalette.hardShadow,
                        borderWidth: MekaarComicMetrics.borderWidth,
                        borderRadius: BorderRadius.circular(
                          MekaarComicMetrics.panelRadius,
                        ),
                        shadowOffset: MekaarComicMetrics.smallShadowOffset,
                      ),
                      child: _ReplyPreview(
                        message: widget.replyMessage!,
                        senderName: widget.replySenderName,
                        primaryAccent: primaryAccent,
                        isSquareStripe: true,
                        onCancel: widget.onCancelReply,
                      ),
                    )
                  : isMecha
                  ? ClipPath(
                      clipper: const MechaChamferClipper(
                        chamfer: MechaThemeTokens.taillessChamfer,
                      ),
                      child: CustomPaint(
                        key: const ValueKey('mecha_reply_preview'),
                        painter: MechaChamferBorderPainter(
                          chamfer: MechaThemeTokens.taillessChamfer,
                          borderColor: isDark
                              ? MechaThemeTokens.armorWhite
                              : MechaThemeTokens.navy,
                          fillColor: mechaGlassBg,
                          bottomAccentColor: MechaThemeTokens.redAccent,
                        ),
                        child: _ReplyPreview(
                          message: widget.replyMessage!,
                          senderName: widget.replySenderName,
                          primaryAccent: primaryAccent,
                          isSquareStripe: true,
                          onCancel: widget.onCancelReply,
                        ),
                      ),
                    )
                  : isNeuro
                  ? Container(
                      key: const ValueKey('neuro_reply_preview'),
                      decoration: BoxDecoration(
                        color: NeuroThemeTokens.roomBg(isDark: isDark),
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(
                          color: NeuroThemeTokens.borderRimFlat(isDark: isDark),
                          width: 2.0,
                        ),
                      ),
                      child: _ReplyPreview(
                        message: widget.replyMessage!,
                        senderName: widget.replySenderName,
                        primaryAccent: NeuroThemeTokens.coral,
                        onCancel: widget.onCancelReply,
                      ),
                    )
                  : isCandy
                  ? Container(
                      key: const ValueKey('candy_reply_preview'),
                      decoration: BoxDecoration(
                        color: CandyThemeTokens.headerBg(isDark: isDark),
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(
                          color: CandyThemeTokens.stickerBorder(isDark: isDark),
                          width: CandyThemeTokens.stickerBorderWidth,
                        ),
                      ),
                      child: _ReplyPreview(
                        message: widget.replyMessage!,
                        senderName: widget.replySenderName,
                        primaryAccent: CandyThemeTokens.accentGraphic(
                          isDark: isDark,
                        ),
                        onCancel: widget.onCancelReply,
                      ),
                    )
                  : isEco
                  ? Container(
                      key: const ValueKey('eco_reply_preview'),
                      decoration: BoxDecoration(
                        color: EcoThemeTokens.headerBg(isDark: isDark),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                          color: EcoThemeTokens.headerBorder(isDark: isDark),
                          width: EcoThemeTokens.borderWidth,
                        ),
                      ),
                      child: _ReplyPreview(
                        message: widget.replyMessage!,
                        senderName: widget.replySenderName,
                        primaryAccent: EcoThemeTokens.accentGraphic(
                          isDark: isDark,
                        ),
                        onCancel: widget.onCancelReply,
                      ),
                    )
                  : MekaarGlassBlurContainer(
                      isFloating: true,
                      borderRadius: BorderRadius.circular(16),
                      border: glassBorder,
                      customColor: glassBg,
                      child: _ReplyPreview(
                        message: widget.replyMessage!,
                        senderName: widget.replySenderName,
                        primaryAccent: primaryAccent,
                        onCancel: widget.onCancelReply,
                      ),
                    ),
            ),
          // Edit mode banner
          if (_isEditMode)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: MekaarGlassBlurContainer(
                isFloating: true,
                borderRadius: BorderRadius.circular(16),
                border: glassBorder,
                customColor: glassBg,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        SolarIconsOutline.pen,
                        size: 16,
                        color: primaryAccent,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Mengedit pesan',
                          style: TextStyle(
                            fontSize: 12,
                            color: primaryAccent,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      Semantics(
                        button: true,
                        excludeSemantics: true,
                        label: 'Batal edit',
                        onTap: widget.onCancelEdit,
                        child: InkWell(
                          onTap: widget.onCancelEdit,
                          borderRadius: BorderRadius.circular(MekaarRadius.pill),
                          child: Container(
                            constraints: const BoxConstraints(
                              minWidth: MekaarSizes.touchTargetMin,
                              minHeight: MekaarSizes.touchTargetMin,
                            ),
                            alignment: Alignment.center,
                            child: Icon(
                              SolarIconsOutline.closeSquare,
                              size: 18,
                              color: primaryAccent,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          // Upload progress indicator (kapsul gelap + spinner putih, tanpa garis mendatar)
          if (_isUploading)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Center(
                child: Container(
                  key: const Key('composer_upload_status_chip'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.72),
                    borderRadius: BorderRadius.circular(MekaarRadius.pill),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          valueColor: AlwaysStoppedAnimation<Color>(
                            Colors.white,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          _uploadStatusText ?? 'Mengirim media...',
                          style: MekaarTypography.caption.copyWith(
                            color: Colors.white,
                            fontWeight: FontWeight.w600,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),

          if (mentionMatches.isNotEmpty)
            _buildMentionAutocompletePanel(
              context,
              mentionMatches,
              primaryAccent,
              glassBorder,
              glassBg,
            ),

          // Main composer row (3 Floating Glass Containers)
          _isVoiceSessionActive
              ? _buildVoiceSessionBar(
                  context,
                  primaryAccent,
                  glassBorder,
                  glassBg,
                  isMecha: isMecha,
                )
              : Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    // ──── Container 1 (Kiri & Tengah): Kapsul Kaca / Panel Komik [ 😀 Emoji | Input Teks | 📎 Lampiran ] ────
                    Expanded(
                      child: () {
                        final textScale = MediaQuery.textScalerOf(
                          context,
                        ).scale(1.0).clamp(1.0, 2.5);
                        final inputBoxConstraints = BoxConstraints(
                          minHeight: 48,
                          maxHeight: 130.0 * textScale,
                        );
                        return isComic
                            ? Container(
                                constraints: inputBoxConstraints,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 4,
                                  vertical: 0,
                                ),
                                decoration: ComicPanelDecoration.panel(
                                  backgroundColor: comicPalette!.incomingBg,
                                  borderColor: comicPalette.mastheadBorder,
                                  shadowColor: comicPalette.hardShadow,
                                  borderWidth: MekaarComicMetrics.borderWidth,
                                  borderRadius: BorderRadius.circular(
                                    MekaarComicMetrics.panelRadius,
                                  ),
                                  shadowOffset:
                                      MekaarComicMetrics.smallShadowOffset,
                                ),
                                child: inputRow,
                              )
                            : isMecha
                            ? MechaComposerFrame(
                                key: const ValueKey('mecha_composer_frame'),
                                constraints: BoxConstraints(
                                  minHeight:
                                      48 +
                                      MechaThemeTokens.composerGlassInset * 2,
                                  maxHeight:
                                      130.0 * textScale +
                                      MechaThemeTokens.composerGlassInset * 2,
                                ),
                                child: MekaarGlassBlurContainer(
                                  key: const ValueKey('mecha_composer_glass'),
                                  isFloating: true,
                                  constraints: inputBoxConstraints,
                                  borderRadius: BorderRadius.zero,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 4,
                                    vertical: 0,
                                  ),
                                  customColor: mechaGlassBg,
                                  child: inputRow,
                                ),
                              )
                            : isPixel
                            ? ConstrainedBox(
                                constraints: inputBoxConstraints,
                                child: ClipPath(
                                  key: const ValueKey('pixel_composer_frame'),
                                  clipper: const _PixelSteppedBoxClipper(),
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      color: pixelBorderColor,
                                    ),
                                    child: Padding(
                                      padding: const EdgeInsets.all(2),
                                      child: ClipPath(
                                        clipper:
                                            const _PixelSteppedBoxClipper(),
                                        child: DecoratedBox(
                                          decoration: BoxDecoration(
                                            color: pixelInputBg,
                                          ),
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 4,
                                              vertical: 0,
                                            ),
                                            child: inputRow,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              )
                            : isNeuro
                            ? Container(
                                key: const ValueKey('neuro_composer_frame'),
                                constraints: inputBoxConstraints,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 4,
                                  vertical: 0,
                                ),
                                decoration: BoxDecoration(
                                  color: NeuroThemeTokens.roomBg(isDark: isDark),
                                  borderRadius: BorderRadius.circular(24),
                                  border: Border.all(
                                    color: NeuroThemeTokens.borderRimFlat(
                                      isDark: isDark,
                                    ),
                                    width: 2.0,
                                  ),
                                ),
                                child: inputRow,
                              )
                            : isCandy
                            ? Container(
                                key: const ValueKey('candy_composer_frame'),
                                constraints: inputBoxConstraints,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 4,
                                  vertical: 0,
                                ),
                                decoration: BoxDecoration(
                                  color: CandyThemeTokens.headerBg(
                                    isDark: isDark,
                                  ),
                                  borderRadius: BorderRadius.circular(24),
                                  border: Border.all(
                                    color: CandyThemeTokens.stickerBorder(
                                      isDark: isDark,
                                    ),
                                    width: CandyThemeTokens.stickerBorderWidth,
                                  ),
                                ),
                                child: inputRow,
                              )
                            : isEco
                            ? Container(
                                key: const ValueKey('eco_composer_frame'),
                                constraints: inputBoxConstraints,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 4,
                                  vertical: 0,
                                ),
                                decoration: BoxDecoration(
                                  color: EcoThemeTokens.headerBg(
                                    isDark: isDark,
                                  ),
                                  borderRadius: BorderRadius.circular(24),
                                  border: Border.all(
                                    color: EcoThemeTokens.headerBorder(
                                      isDark: isDark,
                                    ),
                                    width: EcoThemeTokens.borderWidth,
                                  ),
                                ),
                                child: inputRow,
                              )
                            : MekaarGlassBlurContainer(
                                isFloating: true,
                                constraints: inputBoxConstraints,
                                borderRadius: BorderRadius.circular(24),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 4,
                                  vertical: 0,
                                ),
                                border: glassBorder,
                                customColor: glassBg,
                                child: inputRow,
                              );
                      }(),
                    ),

                    const SizedBox(width: 8),

                    // ──── Container 3 (Kanan): Mikrofon / Kamera / Kirim 🎤 / 📷 / ✈️ ────
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (!_hasText &&
                            !_isEditMode &&
                            !_isVoiceSessionActive) ...[
                            ExcludeSemantics(
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: _toggleQuickActionMode,
                                child: isMecha
                                          ? ClipPath(
                                              clipper: const MechaChamferClipper(
                                                chamfer: MechaThemeTokens
                                                    .chipChamfer,
                                              ),
                                              child: CustomPaint(
                                                painter: MechaChamferBorderPainter(
                                                  chamfer: MechaThemeTokens
                                                      .chipChamfer,
                                                  borderColor: isDark
                                                      ? MechaThemeTokens
                                                            .armorWhite
                                                      : MechaThemeTokens.navy,
                                                  fillColor: isDark
                                                      ? MechaThemeTokens
                                                            .incomingDarkBg
                                                      : MechaThemeTokens
                                                            .armorWhite,
                                                ),
                                                child: Padding(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 6,
                                                        vertical: 3,
                                                      ),
                                                  child: Row(
                                                    mainAxisSize:
                                                        MainAxisSize.min,
                                                    children: [
                                                      Icon(
                                                        _quickActionMode ==
                                                                QuickActionMode
                                                                    .mic
                                                            ? SolarIconsOutline
                                                                  .camera
                                                            : SolarIconsOutline
                                                                  .microphone,
                                                        size: 12,
                                                        color:
                                                            mechaMutedIconColor,
                                                      ),
                                                      const SizedBox(width: 2),
                                                      Icon(
                                                        SolarIconsOutline
                                                            .altArrowUp,
                                                        size: 10,
                                                        color:
                                                            mechaMutedIconColor,
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              ),
                                            )
                                          : isPixel
                                          ? ClipPath(
                                              key: const ValueKey(
                                                'pixel_composer_switcher_chip',
                                              ),
                                              clipper:
                                                  const _PixelSteppedBoxClipper(),
                                              child: DecoratedBox(
                                                decoration: BoxDecoration(
                                                  color: pixelBorderColor,
                                                ),
                                                child: Padding(
                                                  padding:
                                                      const EdgeInsets.all(1.5),
                                                  child: ClipPath(
                                                    clipper:
                                                        const _PixelSteppedBoxClipper(),
                                                    child: DecoratedBox(
                                                      decoration: BoxDecoration(
                                                        color: pixelInputBg,
                                                      ),
                                                      child: Padding(
                                                        padding:
                                                            const EdgeInsets.symmetric(
                                                              horizontal: 6,
                                                              vertical: 3,
                                                            ),
                                                        child: Row(
                                                          mainAxisSize:
                                                              MainAxisSize.min,
                                                          children: [
                                                            Icon(
                                                              _quickActionMode ==
                                                                      QuickActionMode
                                                                          .mic
                                                                  ? SolarIconsOutline
                                                                        .camera
                                                                  : SolarIconsOutline
                                                                        .microphone,
                                                              size: 12,
                                                              color:
                                                                  pixelIconColor,
                                                            ),
                                                            const SizedBox(
                                                              width: 2,
                                                            ),
                                                            Icon(
                                                              SolarIconsOutline
                                                                  .altArrowUp,
                                                              size: 10,
                                                              color:
                                                                  pixelIconColor,
                                                            ),
                                                          ],
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            )
                                          : isNeuro
                                          ? Container(
                                              key: const ValueKey(
                                                'neuro_composer_switcher_badge',
                                              ),
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 6,
                                                    vertical: 3,
                                                  ),
                                              decoration: BoxDecoration(
                                                gradient:
                                                    NeuroThemeTokens.clayGradient(
                                                      isDark: isDark,
                                                    ),
                                                borderRadius:
                                                    BorderRadius.circular(10),
                                                border: Border.all(
                                                  color:
                                                      NeuroThemeTokens.borderRimFlat(
                                                        isDark: isDark,
                                                      ),
                                                  width: 1.5,
                                                ),
                                                boxShadow:
                                                    NeuroThemeTokens.smallRaisedShadows(
                                                      isDark: isDark,
                                                    ),
                                              ),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(
                                                    _quickActionMode ==
                                                            QuickActionMode.mic
                                                        ? SolarIconsOutline
                                                              .camera
                                                        : SolarIconsOutline
                                                              .microphone,
                                                    size: 12,
                                                    color:
                                                        NeuroThemeTokens.textPrimary(
                                                          isDark: isDark,
                                                        ),
                                                  ),
                                                  const SizedBox(width: 2),
                                                  Icon(
                                                    SolarIconsOutline
                                                        .altArrowUp,
                                                    size: 10,
                                                    color:
                                                        NeuroThemeTokens.textPrimary(
                                                          isDark: isDark,
                                                        ),
                                                  ),
                                                ],
                                              ),
                                            )
                                          : isCandy
                                          ? Container(
                                              key: const ValueKey(
                                                'candy_composer_switcher_badge',
                                              ),
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 6,
                                                    vertical: 3,
                                                  ),
                                              decoration: BoxDecoration(
                                                color:
                                                    CandyThemeTokens.headerBg(
                                                      isDark: isDark,
                                                    ),
                                                borderRadius:
                                                    BorderRadius.circular(10),
                                                border: Border.all(
                                                  color:
                                                      CandyThemeTokens.stickerBorder(
                                                        isDark: isDark,
                                                      ),
                                                  width: CandyThemeTokens
                                                      .stickerBorderWidth,
                                                ),
                                              ),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(
                                                    _quickActionMode ==
                                                            QuickActionMode.mic
                                                        ? SolarIconsOutline
                                                              .camera
                                                        : SolarIconsOutline
                                                              .microphone,
                                                    size: 12,
                                                    color:
                                                        CandyThemeTokens.accentText(
                                                          isDark: isDark,
                                                        ),
                                                  ),
                                                  const SizedBox(width: 2),
                                                  Icon(
                                                    SolarIconsOutline
                                                        .altArrowUp,
                                                    size: 10,
                                                    color:
                                                        CandyThemeTokens.accentText(
                                                          isDark: isDark,
                                                        ),
                                                  ),
                                                ],
                                              ),
                                            )
                                          : isEco
                                          ? Container(
                                              key: const ValueKey(
                                                'eco_composer_switcher_badge',
                                              ),
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 6,
                                                    vertical: 3,
                                                  ),
                                              decoration: BoxDecoration(
                                                color: EcoThemeTokens.headerBg(
                                                  isDark: isDark,
                                                ),
                                                borderRadius:
                                                    BorderRadius.circular(10),
                                                border: Border.all(
                                                  color:
                                                      EcoThemeTokens.headerBorder(
                                                        isDark: isDark,
                                                      ),
                                                  width: EcoThemeTokens
                                                      .borderWidth,
                                                ),
                                              ),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(
                                                    _quickActionMode ==
                                                            QuickActionMode.mic
                                                        ? SolarIconsOutline
                                                              .camera
                                                        : SolarIconsOutline
                                                              .microphone,
                                                    size: 12,
                                                    color:
                                                        EcoThemeTokens.accentGraphic(
                                                          isDark: isDark,
                                                        ),
                                                  ),
                                                  const SizedBox(width: 2),
                                                  Icon(
                                                    SolarIconsOutline
                                                        .altArrowUp,
                                                    size: 10,
                                                    color:
                                                        EcoThemeTokens.accentGraphic(
                                                          isDark: isDark,
                                                        ),
                                                  ),
                                                ],
                                              ),
                                            )
                                          : isComic
                                          ? Container(
                                              key: const ValueKey(
                                                'comic_composer_switcher_badge',
                                              ),
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 6,
                                                    vertical: 3,
                                                  ),
                                              decoration:
                                                  ComicPanelDecoration.panel(
                                                    backgroundColor:
                                                        comicPalette!
                                                            .incomingBg,
                                                    borderColor: comicPalette
                                                        .incomingBorder,
                                                    shadowColor:
                                                        comicPalette.hardShadow,
                                                    borderWidth:
                                                        MekaarComicMetrics
                                                            .borderWidth,
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          MekaarComicMetrics
                                                              .panelRadius,
                                                        ),
                                                    shadowOffset:
                                                        MekaarComicMetrics
                                                            .smallShadowOffset,
                                                  ),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(
                                                    _quickActionMode ==
                                                            QuickActionMode.mic
                                                        ? SolarIconsOutline
                                                              .camera
                                                        : SolarIconsOutline
                                                              .microphone,
                                                    size: 12,
                                                    color: comicPalette
                                                        .incomingText,
                                                  ),
                                                  const SizedBox(width: 2),
                                                  Icon(
                                                    SolarIconsOutline
                                                        .altArrowUp,
                                                    size: 10,
                                                    color: comicPalette
                                                        .incomingText,
                                                  ),
                                                ],
                                              ),
                                            )
                                          : Container(
                                              key: const ValueKey(
                                                'default_composer_switcher_badge',
                                              ),
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 6,
                                                    vertical: 3,
                                                  ),
                                              decoration: BoxDecoration(
                                                color: isDark
                                                    ? Colors.black.withValues(
                                                        alpha: 0.5,
                                                      )
                                                    : Colors.white.withValues(
                                                        alpha: 0.85,
                                                      ),
                                                borderRadius:
                                                    BorderRadius.circular(10),
                                                border: Border.all(
                                                  color: primaryAccent
                                                      .withValues(alpha: 0.35),
                                                  width: 0.8,
                                                ),
                                                boxShadow: [
                                                  BoxShadow(
                                                    color: Colors.black
                                                        .withValues(
                                                          alpha: isDark
                                                              ? 0.3
                                                              : 0.08,
                                                        ),
                                                    blurRadius: 4,
                                                    offset: const Offset(0, 1),
                                                  ),
                                                ],
                                              ),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(
                                                    _quickActionMode ==
                                                            QuickActionMode.mic
                                                        ? SolarIconsOutline
                                                              .camera
                                                        : SolarIconsOutline
                                                              .microphone,
                                                    size: 12,
                                                    color: primaryAccent,
                                                  ),
                                                  const SizedBox(width: 2),
                                                  Icon(
                                                    SolarIconsOutline
                                                        .altArrowUp,
                                                    size: 10,
                                                    color: primaryAccent,
                                                  ),
                                                ],
                                              ),
                                            ),
                              ),
                            ),
                          const SizedBox(height: 8),
                        ],
                        SizedBox(
                          width: 48,
                          height: 48,
                          child:
                          Semantics(
                          button: true,
                          excludeSemantics: true,
                          label: _isEditMode
                              ? 'Simpan edit'
                              : (_hasText
                                    ? 'Kirim pesan'
                                    : (_quickActionMode == QuickActionMode.mic
                                          ? 'Rekam suara'
                                          : 'Buka kamera')),
                          hint: (!_hasText &&
                                  !_isEditMode &&
                                  !_isVoiceSessionActive &&
                                  widget.enabled)
                              ? (_quickActionMode == QuickActionMode.mic
                                    ? 'Usap ke atas atau buka tindakan untuk beralih ke kamera'
                                    : 'Usap ke atas atau buka tindakan untuk beralih ke mikrofon')
                              : null,
                          customSemanticsActions: (!_hasText &&
                                  !_isEditMode &&
                                  !_isVoiceSessionActive &&
                                  widget.enabled)
                              ? <CustomSemanticsAction, VoidCallback>{
                                  CustomSemanticsAction(
                                    label:
                                        _quickActionMode == QuickActionMode.mic
                                        ? 'Beralih ke kamera'
                                        : 'Beralih ke mikrofon',
                                  ): _toggleQuickActionMode,
                                }
                              : null,
                          onTap: !widget.enabled
                              ? null
                              : (_isEditMode || _hasText
                                    ? _handleSend
                                    : (_quickActionMode == QuickActionMode.mic
                                          ? _startRecording
                                          : _openUnifiedCamera)),
                          child: GestureDetector(
                            onVerticalDragStart:
                                !widget.enabled || _hasText || _isEditMode
                                ? null
                                : (_) => _quickActionDragDistance = 0,
                            onVerticalDragUpdate:
                                !widget.enabled || _hasText || _isEditMode
                                ? null
                                : (details) {
                                    _quickActionDragDistance +=
                                        details.primaryDelta ?? 0;
                                    if (_quickActionDragDistance <= -20.0) {
                                      _toggleQuickActionMode();
                                      _quickActionDragDistance = 0;
                                    }
                                  },
                            onVerticalDragEnd:
                                !widget.enabled || _hasText || _isEditMode
                                ? null
                                : (details) {
                                    if ((details.primaryVelocity ?? 0) <=
                                        -200.0) {
                                      _toggleQuickActionMode();
                                    }
                                    _quickActionDragDistance = 0;
                                  },
                            onVerticalDragCancel: () =>
                                _quickActionDragDistance = 0,
                            child: PressableScale(
                              onTap: !widget.enabled
                                  ? null
                                  : (_isEditMode || _hasText
                                        ? _handleSend
                                        : (_quickActionMode ==
                                                  QuickActionMode.mic
                                              ? _startRecording
                                              : _openUnifiedCamera)),
                              child: isMecha
                                  ? ClipPath(
                                      clipper: const MechaChamferClipper(
                                        chamfer:
                                            MechaThemeTokens.taillessChamfer,
                                      ),
                                      child: CustomPaint(
                                        key: const ValueKey(
                                          'mecha_composer_action_btn',
                                        ),
                                        painter: MechaChamferBorderPainter(
                                          chamfer:
                                              MechaThemeTokens.taillessChamfer,
                                          borderColor:
                                              MechaThemeTokens.redAccent,
                                          fillColor: widget.enabled
                                              ? (widget.canSend
                                                    ? MechaThemeTokens
                                                          .redAccent
                                                    : MechaThemeTokens
                                                          .redAccent
                                                          .withValues(
                                                            alpha: 0.5,
                                                          ))
                                              : MechaThemeTokens.redAccent
                                                    .withValues(alpha: 0.35),
                                        ),
                                        child: SizedBox(
                                          width: 48,
                                          height: 48,
                                          child: Center(
                                            child: AnimatedSwitcher(
                                              duration: context.motion(
                                                MekaarMotion.fast,
                                              ),
                                              transitionBuilder:
                                                  (child, anim) =>
                                                      ScaleTransition(
                                                        scale: anim,
                                                        child: child,
                                                      ),
                                              child: Icon(
                                                _isEditMode
                                                    ? SolarIconsOutline
                                                          .checkCircle
                                                    : (_hasText
                                                          ? SolarIconsOutline
                                                                .plain
                                                          : (_quickActionMode ==
                                                                    QuickActionMode
                                                                        .mic
                                                                ? SolarIconsOutline
                                                                      .microphone
                                                                : SolarIconsOutline
                                                                      .camera)),
                                                key: ValueKey(
                                                  _isEditMode
                                                      ? 'check'
                                                      : (_hasText
                                                            ? 'send'
                                                            : _quickActionMode
                                                                  .name),
                                                ),
                                                color: Colors.white,
                                                size: 22,
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    )
                                  : isPixel
                                  ? ClipPath(
                                      clipper: const _PixelSteppedBoxClipper(),
                                      child: DecoratedBox(
                                        key: const ValueKey(
                                          'pixel_composer_action_btn',
                                        ),
                                        decoration: const BoxDecoration(
                                          color: PixelThemeTokens.plum,
                                        ),
                                        child: Padding(
                                          padding: const EdgeInsets.all(2),
                                          child: ClipPath(
                                            clipper:
                                                const _PixelSteppedBoxClipper(),
                                            child: DecoratedBox(
                                              decoration: BoxDecoration(
                                                color: widget.enabled
                                                    ? (widget.canSend
                                                          ? PixelThemeTokens
                                                                .terracotta
                                                          : PixelThemeTokens
                                                                .terracotta
                                                                .withValues(
                                                                  alpha: 0.55,
                                                                ))
                                                    : PixelThemeTokens
                                                          .terracotta
                                                          .withValues(
                                                            alpha: 0.35,
                                                          ),
                                              ),
                                              child: SizedBox(
                                                width: 44,
                                                height: 44,
                                                child: Column(
                                                  mainAxisAlignment:
                                                      MainAxisAlignment
                                                          .spaceBetween,
                                                  children: [
                                                    Container(
                                                      height: 3,
                                                      color: PixelThemeTokens
                                                          .terracottaHi,
                                                    ),
                                                    AnimatedSwitcher(
                                                      duration: context.motion(
                                                        MekaarMotion.fast,
                                                      ),
                                                      transitionBuilder:
                                                          (child, anim) =>
                                                              ScaleTransition(
                                                                scale: anim,
                                                                child: child,
                                                              ),
                                                      child: Icon(
                                                        _isEditMode
                                                            ? SolarIconsOutline
                                                                  .checkCircle
                                                            : (_hasText
                                                                  ? SolarIconsOutline
                                                                        .plain
                                                                  : (_quickActionMode ==
                                                                            QuickActionMode
                                                                                .mic
                                                                        ? SolarIconsOutline
                                                                              .microphone
                                                                        : SolarIconsOutline
                                                                              .camera)),
                                                        key: ValueKey(
                                                          _isEditMode
                                                              ? 'check'
                                                              : (_hasText
                                                                    ? 'send'
                                                                    : _quickActionMode
                                                                          .name),
                                                        ),
                                                        color: PixelThemeTokens
                                                            .plum,
                                                        size: 22,
                                                      ),
                                                    ),
                                                    Container(
                                                      height: 3,
                                                      color: PixelThemeTokens
                                                          .terracottaLo,
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    )
                                  : Container(
                                      width: 48,
                                      height: 48,
                                      decoration: isComic
                                          ? ComicPanelDecoration.panel(
                                              backgroundColor: widget.enabled
                                                  ? (widget.canSend
                                                        ? comicPalette!
                                                              .outgoingBg
                                                        : comicPalette!
                                                              .outgoingBg
                                                              .withValues(
                                                                alpha: 0.5,
                                                              ))
                                                  : comicPalette!.outgoingBg
                                                        .withValues(
                                                          alpha: 0.35,
                                                        ),
                                              borderColor:
                                                  comicPalette.outgoingBorder,
                                              shadowColor:
                                                  comicPalette.hardShadow,
                                              borderWidth: MekaarComicMetrics
                                                  .borderWidth,
                                              borderRadius:
                                                  BorderRadius.circular(
                                                    MekaarComicMetrics
                                                        .panelRadius,
                                                  ),
                                              shadowOffset: MekaarComicMetrics
                                                  .smallShadowOffset,
                                            )
                                          : isNeuro
                                          ? BoxDecoration(
                                              shape: BoxShape.circle,
                                              color: widget.enabled
                                                  ? (widget.canSend
                                                        ? NeuroThemeTokens.coral
                                                        : NeuroThemeTokens.coral
                                                              .withValues(
                                                                alpha: 0.5,
                                                              ))
                                                  : NeuroThemeTokens.coral
                                                        .withValues(
                                                          alpha: 0.35,
                                                        ),
                                              boxShadow:
                                                  NeuroThemeTokens.smallRaisedShadows(
                                                    isDark: isDark,
                                                  ),
                                            )
                                          : isCandy
                                          ? BoxDecoration(
                                              shape: BoxShape.circle,
                                              color: widget.enabled
                                                  ? (widget.canSend
                                                        ? CandyThemeTokens
                                                              .skyBlue
                                                        : CandyThemeTokens
                                                              .skyBlue
                                                              .withValues(
                                                                alpha: 0.5,
                                                              ))
                                                  : CandyThemeTokens.skyBlue
                                                        .withValues(
                                                          alpha: 0.35,
                                                        ),
                                              border: Border.all(
                                                color: Colors.white.withValues(
                                                  alpha: 0.85,
                                                ),
                                                width: 2.0,
                                              ),
                                              boxShadow: const [
                                                BoxShadow(
                                                  color: Color(0x407DD3FC),
                                                  blurRadius: 10,
                                                  offset: Offset(0, 3),
                                                ),
                                              ],
                                            )
                                          : isEco
                                          ? BoxDecoration(
                                              shape: BoxShape.circle,
                                              color: widget.enabled
                                                  ? (widget.canSend
                                                        ? EcoThemeTokens
                                                              .sunAccent
                                                        : EcoThemeTokens
                                                              .sunAccent
                                                              .withValues(
                                                                alpha: 0.5,
                                                              ))
                                                  : EcoThemeTokens.sunAccent
                                                        .withValues(
                                                          alpha: 0.35,
                                                        ),
                                              border: isDark
                                                  ? null
                                                  : Border.all(
                                                      color: EcoThemeTokens
                                                          .sunBorderLight,
                                                      width: 1.5,
                                                    ),
                                            )
                                          : BoxDecoration(
                                              shape: BoxShape.circle,
                                              color: widget.enabled
                                                  ? (widget.canSend
                                                        ? primaryAccent
                                                        : primaryAccent
                                                              .withValues(
                                                                alpha: 0.5,
                                                              ))
                                                  : primaryAccent.withValues(
                                                      alpha: 0.35,
                                                    ),
                                              boxShadow: [
                                                BoxShadow(
                                                  color: primaryAccent
                                                      .withValues(alpha: 0.28),
                                                  blurRadius: 8,
                                                  offset: const Offset(0, 2),
                                                ),
                                              ],
                                            ),
                                      child: Stack(
                                        alignment: Alignment.center,
                                        children: [
                                          if (isCandy)
                                            const Positioned.fill(
                                              child: IgnorePointer(
                                                child: ClipOval(
                                                  child: Align(
                                                    alignment:
                                                        Alignment.topCenter,
                                                    child: FractionallySizedBox(
                                                      heightFactor: 0.5,
                                                      widthFactor: 1.0,
                                                      child: DecoratedBox(
                                                        decoration:
                                                            BoxDecoration(
                                                              gradient:
                                                                  CandyThemeTokens
                                                                      .glossSheenGradient,
                                                            ),
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          AnimatedSwitcher(
                                          duration: context.motion(
                                            MekaarMotion.fast,
                                          ),
                                          transitionBuilder: (child, anim) =>
                                              ScaleTransition(
                                                scale: anim,
                                                child: child,
                                              ),
                                          child: Icon(
                                            _isEditMode
                                                ? SolarIconsOutline.checkCircle
                                                : (_hasText
                                                      ? SolarIconsOutline.plain
                                                      : (_quickActionMode ==
                                                                QuickActionMode
                                                                    .mic
                                                            ? SolarIconsOutline
                                                                  .microphone
                                                            : SolarIconsOutline
                                                                  .camera)),
                                            key: ValueKey(
                                              _isEditMode
                                                  ? 'check'
                                                  : (_hasText
                                                        ? 'send'
                                                        : _quickActionMode
                                                              .name),
                                            ),
                                              color: isComic
                                                  ? comicPalette!.outgoingText
                                                  : isNeuro
                                                  ? NeuroThemeTokens
                                                        .coralOnDarkIcon
                                                  : isCandy
                                                  ? CandyThemeTokens
                                                        .sendIconColor
                                                  : isEco
                                                  ? EcoThemeTokens.sunIconColor
                                                  : Colors.white,
                                              size: 22,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                            ),
                          ),
                        ),
                        ),
                      ],
                    ),
                  ],
                ),
          // Panel Emoji
          if (_showEmojiPicker) ...[
            const SizedBox(height: 8),
            MekaarGlassBlurContainer(
              isFloating: true,
              borderRadius: BorderRadius.circular(20),
              border: glassBorder,
              customColor: glassBg ?? MekaarColors.frostedSurfaceOf(context),
              child: _buildEmojiPickerPanel(),
            ),
          ],
        ],
      ),
    );
  }
}

class _BlinkingDot extends StatefulWidget {
  const _BlinkingDot();

  @override
  State<_BlinkingDot> createState() => _BlinkingDotState();
}

class _BlinkingDotState extends State<_BlinkingDot>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: MekaarMotion.loop);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _controller.stop();
      _controller.value = 1.0;
    } else if (!_controller.isAnimating) {
      _controller.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: _controller,
      child: Container(
        width: 8,
        height: 8,
        decoration: const BoxDecoration(
          color: MekaarColors.sosRed,
          shape: BoxShape.circle,
        ),
      ),
    );
  }
}

// ──────────────────────────────────────────────────────────────────────────────────
// Reply Preview Banner
// ──────────────────────────────────────────────────────────────────────────────────
class _ReplyPreview extends StatelessWidget {
  final Message message;
  final String? senderName;
  final Color primaryAccent;
  final bool isSquareStripe;
  final VoidCallback onCancel;

  const _ReplyPreview({
    required this.message,
    this.senderName,
    required this.primaryAccent,
    this.isSquareStripe = false,
    required this.onCancel,
  });

  String _formatPreviewText() {
    if (message.isDeleted) return '🚫 Pesan telah dihapus';
    switch (message.type) {
      case MessageType.image:
        final imagePayload = parseMediaPayload(message);
        if (imagePayload.kind == 'sticker') return '✨ Stiker';
        if (imagePayload.kind == 'gif') return '🎞️ GIF';
        if (imagePayload.caption.trim().isNotEmpty) {
          return '📷 ${imagePayload.caption.trim()}';
        }
        return '📷 Foto';
      case MessageType.video:
        return '🎥 Video';
      case MessageType.voice:
        return '🎙️ Pesan Suara';
      case MessageType.file:
        final fName = message.fileMeta?.fileName ?? 'Berkas / Dokumen';
        return '📄 $fName';
      case MessageType.location:
        return '📍 Lokasi Terbagikan';
      case MessageType.system:
        return '🛡️ Informasi Sistem';
      case MessageType.text:
        return message.content.isNotEmpty ? message.content : 'Pesan';
    }
  }

  @override
  Widget build(BuildContext context) {
    final senderTitle = (senderName != null && senderName!.isNotEmpty)
        ? senderName!
        : 'Pesan';
    final previewBody = _formatPreviewText();

    return GestureDetector(
      onVerticalDragEnd: (details) {
        if (details.primaryVelocity != null && details.primaryVelocity! > 100) {
          HapticService.trigger(MekaarHapticIntent.selection);
          onCancel();
        }
      },
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: MekaarSpacing.md,
          vertical: 8,
        ),
        color: Colors.transparent,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            // Vertical accent stripe
            Container(
              width: 3.5,
              height: 36,
              decoration: BoxDecoration(
                color: primaryAccent,
                borderRadius: isSquareStripe
                    ? BorderRadius.zero
                    : BorderRadius.circular(2),
              ),
            ),
            const SizedBox(width: MekaarSpacing.sm + 2),
            // Text info (Sender & Snippet)
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        SolarIconsOutline.forward,
                        size: 13,
                        color: primaryAccent,
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          'Membalas $senderTitle',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: primaryAccent,
                            fontFamily: MekaarTypography.fontFamily,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    previewBody,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: MekaarColors.textSecondaryOf(context),
                      fontFamily: MekaarTypography.fontFamily,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: MekaarSpacing.sm),
            // Dismiss button
            Material(
              type: MaterialType.transparency,
              child: InkWell(
                onTap: () {
                  HapticService.trigger(MekaarHapticIntent.selection);
                  onCancel();
                },
                borderRadius: BorderRadius.circular(MekaarRadius.pill),
                child: Container(
                  constraints: const BoxConstraints(
                    minWidth: MekaarSizes.touchTargetMin,
                    minHeight: MekaarSizes.touchTargetMin,
                  ),
                  alignment: Alignment.center,
                  child: Icon(
                    SolarIconsOutline.closeCircle,
                    size: 20,
                    color: MekaarColors.textMutedOf(context),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PixelSteppedBoxClipper extends CustomClipper<Path> {
  const _PixelSteppedBoxClipper();

  @override
  Path getClip(Size size) => PixelThemeTokens.buildSteppedPath(size);

  @override
  bool shouldReclip(covariant CustomClipper<Path> oldClipper) => false;
}
