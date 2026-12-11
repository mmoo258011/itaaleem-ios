import 'package:flutter/widgets.dart';
import 'package:itaaleem/core/widgets/app_toast.dart';
import 'package:itaaleem/features/video/data/offline/offline_download_manager.dart';

/// Runs a start/resume/retry download [action] and shows why it didn't
/// start: demo mode, no storage, or YouTube downloads switched off by the
/// admin (`youtube_offline_enabled = false` — the admin's own message).
Future<void> runDownloadAction(
  BuildContext context,
  Future<void> Function() action,
) async {
  try {
    await action();
  } on YoutubeDownloadsDisabledException catch (e) {
    if (context.mounted) AppToast.showError(context, e.message);
  } on DemoModeDownloadException catch (e) {
    if (context.mounted) AppToast.showError(context, e.toString());
  } on InsufficientStorageException catch (e) {
    if (context.mounted) AppToast.showError(context, e.toString());
  }
}
