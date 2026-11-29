// API version negotiation — pure logic against the official capability
// matrix: v1 (12.1.1 datarefs), v2 (12.1.4 commands), v3 (12.4.0 flight
// init), and the pre-12.1.4 fallback (capabilities 404 → null body).

import 'package:flight_studio/sim/xplane/xplane_api_versions.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('picks the highest version both sides support', () {
    final n = negotiateApiVersion({
      'api': {'versions': ['v1', 'v2', 'v3']},
      'x-plane': {'version': '12.4.0'},
    });
    expect(n, isA<NegotiatedApi>());
    expect(n.version, 'v3');
    expect(n.supportsCommands, isTrue);
  });

  test('caps at the client\'s supported set when the server knows more',
      () {
    final n = negotiateApiVersion({
      'api': {'versions': ['v1', 'v2', 'v3', 'v4']},
    });
    expect(n.version, 'v3');
  });

  test('falls back through the server\'s list', () {
    final n = negotiateApiVersion({
      'api': {'versions': ['v1', 'v2']},
    });
    expect(n.version, 'v2');
    expect(n.supportsCommands, isTrue);
  });

  test('null capabilities (pre-12.1.4 capabilities 404) negotiates v1',
      () {
    final n = negotiateApiVersion(null);
    expect(n.version, 'v1');
    expect(n.supportsCommands, isFalse);
  });

  test('an empty/malformed version list is too old', () {
    final n = negotiateApiVersion({
      'api': {'versions': []},
    });
    expect(n, isA<ApiTooOld>());
    final ancient = negotiateApiVersion({});
    expect(ancient, isA<ApiTooOld>());
  });
}
