import 'epoch_day.dart';

/// Days with no session count as rest days in History (requirements FR-15).
/// Nothing is stored for them: they are worked out when the list is read, so
/// they can never fall out of step with the sessions.
abstract final class RestDays {
  /// The days of [year] that History covers, as an inclusive range of
  /// epoch-days, or null when it covers none.
  ///
  /// It starts at the first day with any data (nothing is invented from before
  /// the user began) and ends YESTERDAY: today is still open to log, so it only
  /// appears once it has a session.
  static ({int from, int to})? range({
    required int year,
    required int? firstDataDay,
    required int today,
  }) {
    if (firstDataDay == null) return null;
    final yearStart = EpochDay.fromDate(DateTime(year, 1, 1));
    final yearEnd = EpochDay.fromDate(DateTime(year, 12, 31));
    final from = firstDataDay > yearStart ? firstDataDay : yearStart;
    final yesterday = today - 1;
    final to = yesterday < yearEnd ? yesterday : yearEnd;
    if (from > to) return null;
    return (from: from, to: to);
  }

  /// Days in [from]..[to] (inclusive) that are not in [present], oldest first.
  static List<int> missing({
    required Iterable<int> present,
    required int from,
    required int to,
  }) {
    final have = present.toSet();
    return [
      for (var day = from; day <= to; day++)
        if (!have.contains(day)) day,
    ];
  }
}
