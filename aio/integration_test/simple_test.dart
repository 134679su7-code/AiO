import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/src/rust/frb_generated.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => await RustLib.init());

  testWidgets('AiO state initializes cleanly', (WidgetTester tester) async {
    final state = AioAppState();
    expect(state.global.comicDefaultMode, 'webtoon');
  });
}
