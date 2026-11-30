import 'package:flutter_test/flutter_test.dart';
import 'package:tonfit/domain/epoch_day.dart';
import 'package:tonfit/domain/rest_days.dart';

int day(int y, int m, int d) => EpochDay.fromDate(DateTime(y, m, d));

void main() {
  group('range', () {
    final today = day(2026, 11, 15);

    test('runs from the first day with data to yesterday', () {
      final r = RestDays.range(year: 2026, firstDataDay: day(2026, 10, 19), today: today)!;
      expect(r.from, equals(day(2026, 10, 19)));
      expect(r.to, equals(day(2026, 11, 14)));
    });

    test('today is left out: it is still open to log', () {
      final r = RestDays.range(year: 2026, firstDataDay: day(2026, 11, 14), today: today)!;
      expect(r.to, equals(day(2026, 11, 14)));
      expect(RestDays.range(year: 2026, firstDataDay: day(2026, 11, 15), today: today), isNull);
    });

    test('nothing is invented before the first day with data', () {
      final r = RestDays.range(year: 2026, firstDataDay: day(2026, 3, 10), today: today)!;
      expect(r.from, equals(day(2026, 3, 10)));
    });

    test('later years start on 1 January and earlier years are empty', () {
      final later = RestDays.range(year: 2026, firstDataDay: day(2025, 6, 1), today: today)!;
      expect(later.from, equals(day(2026, 1, 1)));
      expect(RestDays.range(year: 2024, firstDataDay: day(2025, 6, 1), today: today), isNull);
    });

    test('a past year runs to its last day, not to yesterday', () {
      final r = RestDays.range(year: 2025, firstDataDay: day(2025, 6, 1), today: today)!;
      expect(r.to, equals(day(2025, 12, 31)));
    });

    test('no data at all means no rest days', () {
      expect(RestDays.range(year: 2026, firstDataDay: null, today: today), isNull);
    });

    test('a day that has not ended yet in the first year gives an empty range', () {
      expect(RestDays.range(year: 2026, firstDataDay: day(2026, 12, 20), today: day(2026, 12, 20)), isNull);
    });
  });

  group('missing', () {
    test('lists only the days with nothing on them, oldest first', () {
      final missing = RestDays.missing(
        present: [day(2026, 10, 19), day(2026, 10, 22)],
        from: day(2026, 10, 19),
        to: day(2026, 10, 24),
      );
      expect(missing, equals([
        day(2026, 10, 20),
        day(2026, 10, 21),
        day(2026, 10, 23),
        day(2026, 10, 24),
      ]));
    });

    test('nothing missing when every day is present', () {
      expect(
        RestDays.missing(present: [10, 11, 12], from: 10, to: 12),
        isEmpty,
      );
    });

    test('an empty range', () {
      expect(RestDays.missing(present: [], from: 5, to: 4), isEmpty);
    });

    test('a manual rest mark and a session on the same list are not doubled', () {
      expect(RestDays.missing(present: [10, 10, 12], from: 10, to: 12), equals([11]));
    });
  });
}
