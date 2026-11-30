import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';

import 'screens/home_screen.dart';
import 'services/capture_service.dart';
import 'services/ios_capture_control.dart';
import 'services/saver_db.dart';
import 'services/saver_store.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final db = await SaverDb.open();
  final IosCaptureControl? iosCapture;
  if (Platform.isIOS) {
    final engine = SaverStore(db: db);
    await engine.load();
    iosCapture = IosCaptureControl(engine)..start();
  } else {
    FlutterForegroundTask.initCommunicationPort();
    configureCaptureService();
    iosCapture = null;
  }
  final store = SaverStore(
    db: db,
    control: iosCapture ?? ForegroundCaptureControl(),
  );
  await store.load();
  runApp(FotoshareSaver(store: store, iosCapture: iosCapture));
}

class FotoshareSaver extends StatelessWidget {
  const FotoshareSaver({super.key, required this.store, this.iosCapture});
  final SaverStore store;
  final IosCaptureControl? iosCapture;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Fotoshare Saver',
    theme: ThemeData(
      colorSchemeSeed: const Color(0xff1769aa),
      useMaterial3: true,
    ),
    home: HomeScreen(store: store, iosCapture: iosCapture),
  );
}
