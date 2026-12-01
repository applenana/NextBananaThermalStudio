import 'package:flutter_test/flutter_test.dart';
import 'package:banana_thermal/starthermal/baud_settings.dart';

void main() {
  test('automatic probes stop at the configured device maximum', () {
    expect(starThermalMaxAutoBaudOptions, [
      115200,
      921600,
      1000000,
      1500000,
      1850000,
      2000000,
    ]);
    expect(starThermalAutoBaudCandidates(115200), isEmpty);
    expect(starThermalAutoBaudCandidates(921600), [921600]);
    expect(starThermalAutoBaudCandidates(1500000), [
      921600,
      1000000,
      1500000,
    ]);
    expect(starThermalAutoBaudCandidates(2000000), [
      921600,
      1000000,
      1500000,
      1850000,
      2000000,
    ]);
  });

  test('cached baud above the configured maximum is ignored', () {
    expect(isCachedStarThermalBaudAllowed(2000000, 921600), isFalse);
    expect(isCachedStarThermalBaudAllowed(921600, 921600), isTrue);
    expect(isCachedStarThermalBaudAllowed(115200, 2000000), isFalse);
    expect(isCachedStarThermalBaudAllowed(1000000, 2000000), isTrue);
    expect(isCachedStarThermalBaudAllowed(1850000, 2000000), isTrue);
    expect(isCachedStarThermalBaudAllowed(1850000, 1500000), isFalse);
  });
}
