import 'package:shared_preferences/shared_preferences.dart';

class ViewerPreferences {
  static SharedPreferences? _prefs;

  static Future<void> initialize() async {
    _prefs = await SharedPreferences.getInstance();
  }

  static String getString(String key, String fallback) =>
      _prefs?.getString('viewer.$key') ?? fallback;
  static void put(String key, String value) {
    _prefs?.setString('viewer.$key', value);
  }

  static Set<String> hidden(String key) => {
    ...?_prefs?.getStringList('viewer.hidden.$key'),
  };
  static void saveHidden(String key, Set<String> values) {
    _prefs?.setStringList('viewer.hidden.$key', values.toList());
  }
}
