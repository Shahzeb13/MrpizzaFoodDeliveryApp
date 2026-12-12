import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mrpizza/core/providers/location_provider.dart';
import 'package:mrpizza/features/location/data/location_repository.dart';
import 'package:mrpizza/features/location/models/captured_location.dart';
import 'package:mrpizza/features/location/screens/manual_address_sheet.dart';
import 'package:mrpizza/features/profile/models/profile.dart';
import 'package:mrpizza/features/profile/providers/address_selection_provider.dart';

import 'support/fake_location_sources.dart';

void main() {
  testWidgets('a typed address is applied and saved to My Addresses',
      (tester) async {
    String? savedTypedText;

    final container = ProviderContainer(
      overrides: [
        locationRepositoryProvider.overrideWithValue(
          LocationRepository(
            deviceSource: FakeDeviceLocationSource(),
            addressLookup: FakeAddressTextLookup(),
            coordinateLookup: FakeForwardGeocoder(
              coordinates: const CapturedCoordinates(
                latitude: 34.2,
                longitude: 73.2,
              ),
            ),
          ),
        ),
        saveCurrentLocationProvider.overrideWithValue(
          ({String? typedText}) async {
            savedTypedText = typedText;
            return SaveLocationResult(
              address: UserAddress(
                id: 'addr-1',
                userId: 'user-1',
                label: 'Home',
                addressLine: typedText ?? '',
              ),
              wasCreated: true,
            );
          },
        ),
      ],
    );

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () => showManualAddressSheet(context),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('Enter address manually'), findsOneWidget);

    await tester.enterText(
      find.byKey(const Key('manual-address-field')),
      'House 9, Street 3, Abbottabad',
    );
    await tester.tap(find.byKey(const Key('manual-address-save')));
    await tester.pumpAndSettle();

    expect(savedTypedText, 'House 9, Street 3, Abbottabad');
    expect(
      container.read(locationProvider).address,
      'House 9, Street 3, Abbottabad',
    );
    expect(find.text('Enter address manually'), findsNothing);
  });
}
