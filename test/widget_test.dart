// This is a basic Flutter widget test.
//
// To perform an interaction with a widget in your test, use the WidgetTester
// utility in the flutter_test package. For example, you can send tap and scroll
// gestures. You can also use WidgetTester to find child widgets in the widget
// tree, read text, and verify that the values of widget properties are correct.

import 'package:flutter_test/flutter_test.dart';
import 'package:sos_connect/main.dart';

void main() {
  testWidgets('SOS Connect app displays its main interface',
      (WidgetTester tester) async {
    await tester.pumpWidget(const SOSConnectApp());

    expect(find.text('SOS Connect'), findsOneWidget);
    expect(find.text('SEND SOS'), findsOneWidget);
    expect(find.text('Create group'), findsOneWidget);
    expect(find.text('Join with code'), findsOneWidget);

    // Allow pending asynchronous UI work to settle without waiting
    // indefinitely for network requests or WebSocket connections.
    await tester.pump(const Duration(milliseconds: 100));
  });
}
