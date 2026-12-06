import 'package:shared_preferences/shared_preferences.dart';

/// Stores only the local ENIGMA introduction visibility choice.
class EnigmaIntroPreference {
  EnigmaIntroPreference._();

  static const String _hiddenKey = 'fenyvo_enigma_intro_hidden_v1';

  static Future<bool> shouldShow() async {
    final prefs = await SharedPreferences.getInstance();
    return !(prefs.getBool(_hiddenKey) ?? false);
  }

  static Future<void> setHidden(bool hidden) async {
    final prefs = await SharedPreferences.getInstance();
    final saved = await prefs.setBool(_hiddenKey, hidden);
    if (!saved) {
      throw StateError('ENIGMA introduction preference was not saved');
    }
  }
}
