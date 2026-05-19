import 'package:flutter_test/flutter_test.dart';

import 'package:mac_remote/main.dart';

void main() {
  testWidgets('app renders title and volume controls', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const MacRemoteApp());
    await tester.pump();

    expect(find.text('Mac Remote'), findsOneWidget);
    expect(find.text('Volume'), findsOneWidget);
    expect(find.text('Mute'), findsOneWidget);
  });
}
