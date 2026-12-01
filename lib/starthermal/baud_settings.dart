const String starThermalMaxBaudPreferenceKey = 'starthermal.maxAutoBaud';
const String starThermalBaudTolerancePreferenceKey =
    'starthermal.baudTolerance';
const bool defaultStarThermalBaudTolerance = false;
const int defaultStarThermalMaxAutoBaud = 2000000;
const List<int> starThermalSupportedBauds = [
  115200,
  921600,
  1000000,
  1500000,
  1850000,
  2000000,
];
const List<int> starThermalMaxAutoBaudOptions = starThermalSupportedBauds;

List<int> starThermalAutoBaudCandidates(int maxBaud) => const [
  921600,
  1000000,
  1500000,
  1850000,
  2000000,
].where((baud) => baud <= maxBaud).toList(growable: false);

bool isCachedStarThermalBaudAllowed(int? baud, int maxBaud) =>
    baud != null &&
    baud > 115200 &&
    baud <= maxBaud &&
    starThermalMaxAutoBaudOptions.contains(baud);
