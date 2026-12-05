import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Reads and caches the Play Store Install Referrer so signup can prefill a code.
class InstallReferrerService {
  InstallReferrerService._();

  static const MethodChannel _channel =
      MethodChannel('com.ugotaxi.user/install_referrer');
  static const String _savedCodeKey = 'pending_user_referral_code';

  static Future<String?> getReferralCode() async {
    final preferences = await SharedPreferences.getInstance();
    final savedCode = preferences.getString(_savedCodeKey)?.trim();
    if (savedCode != null && savedCode.isNotEmpty) return savedCode;

    try {
      final raw = await _channel.invokeMethod<String>('getInstallReferrer');
      final code = _extractCode(raw);
      if (code == null || code.isEmpty) return null;
      await preferences.setString(_savedCodeKey, code);
      return code;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  static Future<void> clearPendingReferralCode() async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.remove(_savedCodeKey);
  }

  static String? _extractCode(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final value = raw.trim();
    Map<String, String> parameters;
    final uri = Uri.tryParse(value);
    if (uri != null && uri.hasQuery) {
      parameters = uri.queryParameters;
    } else {
      try {
        parameters = Uri.splitQueryString(value.replaceFirst('?', ''));
      } on FormatException {
        return null;
      }
    }

    final code = parameters['referral_code'] ??
        parameters['referralCode'] ??
        parameters['code'];
    return code?.trim().isNotEmpty == true ? code!.trim() : null;
  }
}
