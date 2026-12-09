
import 'dart:math' as math;

/// SHAMTUR SCAN - Demo Data
/// جميع القراءات والأعطال في هذا الملف تجريبية فقط.
class DemoObdData {
  DemoObdData._();

  static const String vehicle = 'Toyota Camry 2020 (DEMO)';
  static const String vin = 'DEMO1234567890001';
  static const int mileage = 85420;

  static const List<Map<String, String>> troubleCodes = [
    {
      'code': 'P0301',
      'description': 'Cylinder 1 Misfire Detected',
      'status': 'Stored',
    },
    {
      'code': 'P0171',
      'description': 'System Too Lean - Bank 1',
      'status': 'Pending',
    },
    {
      'code': 'P0420',
      'description': 'Catalyst System Efficiency Below Threshold',
      'status': 'Stored',
    },
  ];

  /// قراءات محرك تجريبية تتغير مع مرور الوقت.
  static Map<String, double> liveValues() {
    final seconds =
        DateTime.now().millisecondsSinceEpoch / 1000;

    return {
      'rpm': 850 + 120 * math.sin(seconds * 0.7),
      'speed': 0,
      'coolant': 88 + 2 * math.sin(seconds * 0.15),
      'engine_load': 24 + 5 * math.sin(seconds * 0.4),
      'throttle': 12 + 3 * math.sin(seconds * 0.5),
      'intake_temp': 32 + 1.5 * math.sin(seconds * 0.2),
      'voltage': 14.1 + 0.15 * math.sin(seconds * 0.3),
      'fuel_level': 68,
    };
  }

  static const Map<String, String> units = {
    'rpm': 'RPM',
    'speed': 'km/h',
    'coolant': '°C',
    'engine_load': '%',
    'throttle': '%',
    'intake_temp': '°C',
    'voltage': 'V',
    'fuel_level': '%',
  };
}

