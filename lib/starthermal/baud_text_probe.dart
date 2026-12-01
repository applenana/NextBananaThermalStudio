/// Weak evidence for trying a baud rate, never a validated device response.
/// Each instance belongs to one GetBaud query after the host rate has settled.
class BaudTextProbe {
  BaudTextProbe(this.target);
  final int target;
  final List<int> _bytes = [];

  void add(List<int> bytes) {
    _bytes.addAll(bytes.take((4096 - _bytes.length).clamp(0, bytes.length)));
  }

  bool get matches {
    final text = String.fromCharCodes(_bytes);
    // Do not combine an API name from one response with a number in another.
    final records = text.split(RegExp(r'(?="api"\s*:)'));
    for (final record in records) {
      if (!RegExp(r'^"api"\s*:\s*"GetBaud"').hasMatch(record) ||
          !RegExp(r'"ok"\s*:\s*true\s*[,}]').hasMatch(record) ||
          RegExp(r'"ok"\s*:\s*false\s*[,}]').hasMatch(record)) {
        continue;
      }
      final rates = RegExp(
        r'"baud"\s*:\s*(\d+)\s*[,}]',
      ).allMatches(record).map((match) => int.tryParse(match[1]!)).toList();
      if (rates.isNotEmpty && rates.every((rate) => rate == target)) {
        return true;
      }
    }
    return false;
  }
}
