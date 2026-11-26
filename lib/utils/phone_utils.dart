import 'package:shamsi_date/shamsi_date.dart';

class PhoneUtils {
  static const _persianDigits = ['۰', '۱', '۲', '۳', '۴', '۵', '۶', '۷', '۸', '۹'];
  static const _arabicDigits = ['٠', '١', '٢', '٣', '٤', '٥', '٦', '٧', '٨', '٩'];

  static String toEnglishDigits(String input) {
    var out = input;
    for (var i = 0; i < 10; i++) {
      out = out.replaceAll(_persianDigits[i], '$i');
      out = out.replaceAll(_arabicDigits[i], '$i');
    }
    return out;
  }

  static String toPersianDigits(String input) {
    var out = input;
    for (var i = 0; i < 10; i++) {
      out = out.replaceAll('$i', _persianDigits[i]);
    }
    return out;
  }

  /// Normalizes phone numbers so `+989123456789`, `00989123456789`, and `09123456789`
  /// map to the same conversation thread key.
  static String normalizePhone(String raw) {
    final english = toEnglishDigits(raw).trim();
    if (english.isEmpty) return '';
    // Keep alphanumeric sender IDs (e.g. "IRANCELL" or "BankMelli") intact
    final hasLetters = RegExp(r'[a-zA-Z\u0600-\u06FF]').hasMatch(english);
    if (hasLetters) {
      return english.toLowerCase();
    }
    var digits = english.replaceAll(RegExp(r'[^0-9+]'), '');
    if (digits.startsWith('0098')) {
      digits = '0${digits.substring(4)}';
    } else if (digits.startsWith('+98')) {
      digits = '0${digits.substring(3)}';
    } else if (digits.startsWith('98') && digits.length >= 12) {
      digits = '0${digits.substring(2)}';
    } else if (digits.startsWith('9') && digits.length == 10) {
      digits = '0$digits';
    }
    return digits;
  }

  static bool looksLikePhoneNumber(String input) {
    final trimmed = toEnglishDigits(input).trim();
    if (trimmed.isEmpty) return false;
    return RegExp(r'^[+0-9\s\-()]{4,}$').hasMatch(trimmed);
  }

  static String formatJalaliTime(int timestampMs) {
    if (timestampMs <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(timestampMs).toLocal();
    final now = DateTime.now();
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    final timeStr = '$hh:$mm';

    final today = DateTime(now.year, now.month, now.day);
    final msgDay = DateTime(dt.year, dt.month, dt.day);
    final diffDays = today.difference(msgDay).inDays;

    if (diffDays == 0) {
      return toPersianDigits('امروز • $timeStr');
    } else if (diffDays == 1) {
      return toPersianDigits('دیروز • $timeStr');
    } else {
      final j = Jalali.fromDateTime(dt);
      final m = j.month.toString().padLeft(2, '0');
      final d = j.day.toString().padLeft(2, '0');
      return toPersianDigits('${j.year}/$m/$d • $timeStr');
    }
  }

  static String formatDuration(int seconds) {
    if (seconds <= 0) return '۰ ثانیه';
    final mins = seconds ~/ 60;
    final secs = seconds % 60;
    if (mins == 0) {
      return toPersianDigits('$secs ثانیه');
    }
    return toPersianDigits('$mins دقیقه و $secs ثانیه');
  }
}
