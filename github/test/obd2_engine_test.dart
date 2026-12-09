
import 'package:flutter_test/flutter_test.dart';
import 'package:shamtur_scan_professional/diagnostics/obd2_engine.dart';

void main() {
  group('OBD-II response decoder', () {
    test('parses a positive RPM response', () {
      final bytes = Obd2Decoder.parsePidResponse(
        '010C\r410C1AF8\r>',
        mode: 0x01,
        pid: 0x0C,
        expectedDataBytes: 2,
      );

      expect(bytes, [0x1A, 0xF8]);
      expect(Obd2Decoder.decodePidValue(0x0C, bytes!), 1726.0);
    });

    test('decodes coolant temperature', () {
      expect(Obd2Decoder.decodePidValue(0x05, [0x7B]), 83.0);
    });

    test('decodes throttle percentage', () {
      expect(
        Obd2Decoder.decodePidValue(0x11, [0x80]),
        closeTo(50.1960784, 0.0001),
      );
    });

    test('decodes stored DTC P0133 and ignores padding', () {
      final codes = Obd2Decoder.decodeTroubleCodes(
        '43 01 33 00 00',
        pending: false,
      );

      expect(codes, hasLength(1));
      expect(codes.single.code, 'P0133');
      expect(codes.single.pending, isFalse);
    });

    test('decodes pending DTC P0171', () {
      final codes = Obd2Decoder.decodeTroubleCodes(
        '47 01 71 00 00',
        pending: true,
      );

      expect(codes, hasLength(1));
      expect(codes.single.code, 'P0171');
      expect(codes.single.pending, isTrue);
    });

    test('decodes supported PID bit mask', () {
      final pids = Obd2Decoder.decodeSupportedPids(
        [0xBE, 0x3F, 0xA8, 0x13],
      );
      expect(pids, contains(1));
      expect(pids, contains(3));
      expect(pids, contains(4));
      expect(pids, contains(5));
      expect(pids, contains(6));
      expect(pids, contains(7));
      expect(pids, contains(32));
    });
  });
}
