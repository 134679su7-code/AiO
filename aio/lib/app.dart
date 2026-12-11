import 'package:material_ui/material_ui.dart';

import 'package:aio/core/layout/aio_shell.dart';
import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/features/update/update_controller.dart';

class AioApp extends StatelessWidget {
  final AioAppState appState;
  final MusicController music;
  final SyncController sync;
  final UpdateController updater;

  const AioApp({
    super.key,
    required this.appState,
    required this.music,
    required this.sync,
    required this.updater,
  });

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: appState,
      builder: (context, _) {
        final customFont = appState.device.customFontFamily;
        return MaterialApp(
          title: 'AiO',
          debugShowCheckedModeBanner: false,
          locale: const Locale('zh', 'CN'),
          theme: AioTheme.light(customFont: customFont),
          darkTheme: AioTheme.dark(customFont: customFont),
          themeMode: appState.themeMode,
          builder: (context, child) => ColoredBox(
            color: Theme.of(context).scaffoldBackgroundColor,
            child: child ?? const SizedBox.shrink(),
          ),
          home: AioShell(
            appState: appState,
            music: music,
            sync: sync,
            updater: updater,
          ),
        );
      },
    );
  }
}
