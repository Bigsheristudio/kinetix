import 'package:flutter_test/flutter_test.dart';
import 'package:kinetix_mobile/main.dart';

void main() {
  testWidgets('Kinetix workspace renders trackpad view', (WidgetTester tester) async {
    await tester.pumpWidget(const KinetixApp());
    expect(find.text('PRECISION TRACKPAD'), findsOneWidget);
  });
}
