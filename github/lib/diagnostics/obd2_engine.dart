import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bluetooth_serial_next/bluetooth_serial_next.dart' as bt;
import 'package:usb_serial_next/usb_serial_next.dart' as usb;

/// Transport types supported by the generic ELM327 serial engine.
enum ObdTransportKind { bluetoothClassic, usbSerial, wifiTcp }

class ObdDiscoveredDevice {
  const ObdDiscoveredDevice({
    required this.kind,
    required this.id,
    required this.name,
    required this.details,
    this.nativeDevice,
  });

  final ObdTransportKind kind;
  final String id;
  final String name;
  final String details;
  final dynamic nativeDevice;
}

class ObdConnectResult {
  const ObdConnectResult({
    required this.adapterName,
    required this.protocol,
    required this.ecuResponding,
    required this.initializationResponse,
  });

  final String adapterName;
  final String protocol;
  final bool ecuResponding;
  final String initializationResponse;
}

class ObdLiveValue {
  const ObdLiveValue({
    required this.pid,
    required this.name,
    required this.value,
    required this.unit,
  });

  final int pid;
  final String name;
  final double? value;
  final String unit;
}

class ObdTroubleCode {
  const ObdTroubleCode({required this.code, required this.pending});

  final String code;
  final bool pending;
}

/// A small transport abstraction shared by Bluetooth SPP, USB serial and TCP.
class _ObdTransport {
  _ObdTransport({
    required this.input,
    required this.writeBytes,
    required this.closeTransport,
    required this.description,
  });

  final Stream<List<int>> input;
  final Future<void> Function(List<int>) writeBytes;
  final Future<void> Function() closeTransport;
  final String description;
  bool _open = true;

  bool get isOpen => _open;

  Future<void> write(List<int> bytes) async {
    if (!_open) throw StateError('OBD transport is closed.');
    await writeBytes(bytes);
  }

  Future<void> close() async {
    if (!_open) return;
    _open = false;
    await closeTransport();
  }
}

/// ELM327 / OBD-II engine. It deliberately separates adapter connectivity
/// from ECU responsiveness: an adapter may connect while the vehicle ignition
/// is off or the vehicle does not support the requested service.
class Obd2Engine {
  Obd2Engine._();

  static final Obd2Engine instance = Obd2Engine._();

  _ObdTransport? _transport;
  StreamSubscription<List<int>>? _inputSubscription;
  Completer<String>? _pendingResponse;
  final StringBuffer _responseBuffer = StringBuffer();
  bool _commandBusy = false;
  bool _adapterReady = false;
  bool _ecuResponding = false;
  String _adapterName = '';
  String _protocol = '';
  Set<int>? _supportedPids;

  bool get isConnected => _transport?.isOpen == true && _adapterReady;
  bool get ecuResponding => _ecuResponding;
  String get adapterName => _adapterName;
  String get protocol => _protocol;
  String get transportDescription => _transport?.description ?? '';

  // ---------------------------------------------------------------------------
  // Device discovery
  // ---------------------------------------------------------------------------

  Future<List<ObdDiscoveredDevice>> scanBluetoothDevices({
    Duration scanDuration = const Duration(seconds: 12),
  }) async {
    final bluetooth = bt.BluetoothSerial.instance;
    final permitted = await bluetooth.requestPermissions(scan: true);
    if (!permitted) {
      throw const ObdEngineException(
        'إذن الأجهزة القريبة أو البلوتوث غير ممنوح. اسمح به من إعدادات الهاتف.',
      );
    }
    final enabled = await bluetooth.requestEnable();
    if (!enabled) {
      throw const ObdEngineException('يجب تشغيل Bluetooth للبحث عن أجهزة الفحص.');
    }

    final found = <String, ObdDiscoveredDevice>{};

    // Include already-paired adapters first.
    final paired = await bluetooth.bondedDevices();
    for (final device in paired) {
      final address = device.address;
      final name = (device.name ?? '').trim();
      found[address] = ObdDiscoveredDevice(
        kind: ObdTransportKind.bluetoothClassic,
        id: address,
        name: name.isEmpty ? 'Bluetooth device' : name,
        details: 'مقترن • $address',
      );
    }

    final done = Completer<void>();
    final discovery = bluetooth.discover();
    final subscription = discovery.listen(
      (device) {
        final address = device.address;
        final rawName = (device.name ?? '').trim();
        final rssi = device.rssi;
        found[address] = ObdDiscoveredDevice(
          kind: ObdTransportKind.bluetoothClassic,
          id: address,
          name: rawName.isEmpty ? 'Unknown Bluetooth device' : rawName,
          details: '${rssi == null ? '' : '$rssi dBm • '}$address',
        );
      },
      onError: (Object error, StackTrace stack) {
        if (!done.isCompleted) done.completeError(error, stack);
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
    );

    try {
      await Future.any<void>([
        done.future,
        Future<void>.delayed(scanDuration),
      ]);
    } finally {
      await subscription.cancel();
    }

    return found.values.toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  }

  Future<List<ObdDiscoveredDevice>> scanUsbDevices() async {
    final usbSerial = usb.UsbSerial.instance;
    final devices = await usbSerial.listDevices();
    final result = <ObdDiscoveredDevice>[];

    for (final dynamic device in devices) {
      bool serial = true;
      try {
        serial = device.isSerial == true;
      } catch (_) {
        serial = true;
      }
      if (!serial) continue;

      String readString(String property, String fallback) {
        try {
          final value = switch (property) {
            'productName' => device.productName,
            'deviceName' => device.deviceName,
            'manufacturerName' => device.manufacturerName,
            'serialNumber' => device.serialNumber,
            _ => null,
          };
          final text = value?.toString().trim() ?? '';
          return text.isEmpty ? fallback : text;
        } catch (_) {
          return fallback;
        }
      }

      final product = readString('productName', 'USB serial adapter');
      final deviceName = readString('deviceName', 'USB');
      final manufacturer = readString('manufacturerName', '');
      final serialNumber = readString('serialNumber', '');
      final details = [
        if (manufacturer.isNotEmpty) manufacturer,
        if (serialNumber.isNotEmpty) 'SN $serialNumber',
        deviceName,
      ].join(' • ');

      result.add(ObdDiscoveredDevice(
        kind: ObdTransportKind.usbSerial,
        id: deviceName,
        name: product,
        details: details,
        nativeDevice: device,
      ));
    }

    return result;
  }

  // ---------------------------------------------------------------------------
  // Connect transports
  // ---------------------------------------------------------------------------

  Future<ObdConnectResult> connectBluetooth(String address) async {
    await disconnect();
    final bluetooth = bt.BluetoothSerial.instance;
    if (!await bluetooth.requestPermissions()) {
      throw const ObdEngineException('لم يتم منح إذن Bluetooth.');
    }
    if (!await bluetooth.requestEnable()) {
      throw const ObdEngineException('Bluetooth غير مشغّل.');
    }

    // Most ELM327 SPP adapters expose the standard serial service. A number
    // of clones omit that service record and require RFCOMM channel 1, so try
    // the standard route first and then the explicit channel route.
    try {
      final port = await bluetooth.open(
        address,
        timeout: const Duration(seconds: 18),
      );
      final transport = _ObdTransport(
        input: port.input,
        writeBytes: (bytes) => port.write(bytes),
        closeTransport: () => port.close(),
        description: 'Bluetooth SPP • $address',
      );
      return await _attachAndInitialize(transport);
    } catch (firstError) {
      await disconnect();
      try {
        final port = await bluetooth.open(
          address,
          channel: 1,
          timeout: const Duration(seconds: 18),
        );
        final transport = _ObdTransport(
          input: port.input,
          writeBytes: (bytes) => port.write(bytes),
          closeTransport: () => port.close(),
          description: 'Bluetooth SPP channel 1 • $address',
        );
        return await _attachAndInitialize(transport);
      } catch (channelError) {
        await disconnect();
        throw ObdEngineException(
          'تعذر فتح اتصال ELM327 عبر Bluetooth. المحاولة القياسية: $firstError. قناة RFCOMM 1: $channelError',
        );
      }
    }
  }

  Future<ObdConnectResult> connectUsb(dynamic usbDevice) async {
    await disconnect();
    final usbSerial = usb.UsbSerial.instance;
    Object? firstError;

    // ELM327 adapters commonly use 38400 or 115200 baud. Try 38400 first,
    // then reopen at 115200 if the adapter does not identify itself.
    for (final baudRate in const [38400, 115200]) {
      try {
        // Keep the opened port in a final, non-null variable. This avoids
        // nullable promotion problems inside the transport callbacks.
        final openedPort = await usbSerial.open(
          usbDevice,
          config: usb.SerialConfig(baudRate: baudRate),
        );
        final transport = _ObdTransport(
          input: openedPort.input,
          writeBytes: (bytes) => openedPort.write(bytes),
          closeTransport: () => openedPort.close(),
          description: 'USB serial • $baudRate baud',
        );
        return await _attachAndInitialize(transport);
      } catch (error) {
        firstError ??= error;
        await disconnect();
      }
    }
    throw ObdEngineException(
      'تعذر تهيئة محول USB عند 38400 أو 115200 baud. تحقق من نوع المحول ومعدل الاتصال. $firstError',
    );
  }

  Future<ObdConnectResult> connectWifi({
    required String host,
    required int port,
  }) async {
    await disconnect();
    if (host.trim().isEmpty || port < 1 || port > 65535) {
      throw const ObdEngineException('عنوان IP أو منفذ Wi-Fi غير صحيح.');
    }

    final socket = await Socket.connect(
      host.trim(),
      port,
      timeout: const Duration(seconds: 12),
    );
    socket.setOption(SocketOption.tcpNoDelay, true);

    final transport = _ObdTransport(
      input: socket,
      writeBytes: (bytes) async {
        socket.add(bytes);
        await socket.flush();
      },
      closeTransport: () async => socket.destroy(),
      description: 'Wi-Fi TCP • ${host.trim()}:$port',
    );
    return _attachAndInitialize(transport);
  }

  Future<ObdConnectResult> _attachAndInitialize(_ObdTransport transport) async {
    _transport = transport;
    _adapterReady = false;
    _ecuResponding = false;
    _adapterName = '';
    _protocol = '';
    _supportedPids = null;
    _responseBuffer.clear();

    _inputSubscription = transport.input.listen(
      _onBytes,
      onError: _onTransportError,
      onDone: _onTransportClosed,
      cancelOnError: false,
    );

    try {
      // ELM327 reset and standard command setup.
      final reset = await _sendCommand('ATZ', timeout: const Duration(seconds: 9));
      if (reset.trim().isEmpty || reset.toUpperCase().contains('?')) {
        throw const ObdEngineException('لم يستجب محول الفحص لأمر إعادة التهيئة ATZ.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 350));
      await _sendCommand('ATE0'); // echo off
      await _sendCommand('ATL0'); // linefeeds off
      await _sendCommand('ATS0'); // spaces off
      await _sendCommand('ATH0'); // headers off for standard OBD responses
      await _sendCommand('ATSP0'); // automatic protocol detection

      final adapterInfo = await _sendCommand('ATI');
      if (adapterInfo.trim().isEmpty || adapterInfo.contains('?')) {
        throw const ObdEngineException('تعذر التعرف على محول ELM327 عبر أمر ATI.');
      }
      _adapterName = adapterInfo.replaceAll(RegExp(r'[\r\n>]'), ' ').trim();

      final protocol = await _sendCommand('ATDPN');
      _protocol = protocol.replaceAll(RegExp(r'[^0-9A-Fa-f]'), '').trim();

      // Mode 01 PID 00 both confirms ECU response and reports supported PIDs.
      final supportResponse = await _sendCommand(
        '0100',
        timeout: const Duration(seconds: 12),
      );
      final supportBytes = Obd2Decoder.parsePidResponse(
        supportResponse,
        mode: 0x01,
        pid: 0x00,
        expectedDataBytes: 4,
      );
      _ecuResponding = supportBytes != null;
      if (supportBytes != null) {
        _supportedPids = Obd2Decoder.decodeSupportedPids(
          supportBytes,
          firstPid: 1,
        );

        // Request the next supported-PID ranges only while the previous range
        // indicates more data. This allows PIDs such as fuel level (0x2F) and
        // control-module voltage (0x42) to be checked correctly.
        for (final range in const [0x20, 0x40, 0x60]) {
          final rangeHex = range.toRadixString(16).padLeft(2, '0').toUpperCase();
          final rangeResponse = await _sendCommand('01$rangeHex');
          final rangeBytes = Obd2Decoder.parsePidResponse(
            rangeResponse,
            mode: 0x01,
            pid: range,
            expectedDataBytes: 4,
          );
          if (rangeBytes == null) break;
          _supportedPids!.addAll(Obd2Decoder.decodeSupportedPids(
            rangeBytes,
            firstPid: range + 1,
          ));
        }
      }

      _adapterReady = true;
      return ObdConnectResult(
        adapterName: _adapterName,
        protocol: _protocol,
        ecuResponding: _ecuResponding,
        initializationResponse: supportResponse,
      );
    } catch (_) {
      await disconnect();
      rethrow;
    }
  }

  void _onBytes(List<int> bytes) {
    for (final byte in bytes) {
      final char = String.fromCharCode(byte);
      if (char == '>') {
        final pending = _pendingResponse;
        if (pending != null && !pending.isCompleted) {
          pending.complete(_responseBuffer.toString());
        }
        _responseBuffer.clear();
      } else {
        _responseBuffer.write(char);
      }
    }
  }

  void _onTransportError(Object error, StackTrace stack) {
    final pending = _pendingResponse;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(ObdEngineException('انقطع الاتصال بالمحول: $error'));
    }
    _adapterReady = false;
    _ecuResponding = false;
  }

  void _onTransportClosed() {
    final pending = _pendingResponse;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(
        const ObdEngineException('أغلق محول الفحص الاتصال.'),
      );
    }
    _adapterReady = false;
    _ecuResponding = false;
  }

  Future<String> _sendCommand(
    String command, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final transport = _transport;
    if (transport == null || !transport.isOpen) {
      throw const ObdEngineException('لا يوجد محول فحص متصل.');
    }
    if (_commandBusy) {
      throw const ObdEngineException('هناك أمر تشخيص قيد التنفيذ. حاول بعد لحظة.');
    }

    _commandBusy = true;
    _responseBuffer.clear();
    final completer = Completer<String>();
    _pendingResponse = completer;

    try {
      await transport.write(ascii.encode('$command\r'));
      final raw = await completer.future.timeout(timeout);
      return _cleanResponse(raw, command);
    } on TimeoutException {
      throw ObdEngineException('انتهت مهلة انتظار رد المحول على الأمر $command.');
    } finally {
      if (identical(_pendingResponse, completer)) _pendingResponse = null;
      _commandBusy = false;
    }
  }

  String _cleanResponse(String raw, String command) {
    final lines = raw
        .replaceAll('\r', '\n')
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .where((line) => line.toUpperCase() != command.toUpperCase())
        .where((line) => !line.toUpperCase().startsWith('SEARCHING'))
        .toList();
    return lines.join('\n').trim();
  }

  // ---------------------------------------------------------------------------
  // OBD-II services
  // ---------------------------------------------------------------------------

  Future<List<ObdTroubleCode>> readTroubleCodes({bool includePending = true}) async {
    _requireEcu();
    final results = <ObdTroubleCode>[];

    final stored = await _sendCommand('03', timeout: const Duration(seconds: 12));
    results.addAll(Obd2Decoder.decodeTroubleCodes(stored, pending: false));

    if (includePending) {
      final pending = await _sendCommand('07', timeout: const Duration(seconds: 12));
      results.addAll(Obd2Decoder.decodeTroubleCodes(pending, pending: true));
    }

    final unique = <String, ObdTroubleCode>{};
    for (final code in results) {
      unique['${code.pending ? 'P' : 'S'}:${code.code}'] = code;
    }
    return unique.values.toList();
  }

  Future<String> clearTroubleCodes() async {
    _requireEcu();
    // Mode 04 clears emissions-related diagnostic information and resets
    // readiness monitors. The UI must obtain explicit user confirmation.
    final response = await _sendCommand('04', timeout: const Duration(seconds: 15));
    final compact = response.toUpperCase().replaceAll(RegExp(r'[^0-9A-F]'), '');
    if (!compact.contains('44')) {
      throw ObdEngineException(
        'لم تؤكد وحدة التحكم قبول أمر مسح الأعطال. رد السيارة: ${response.isEmpty ? 'لا يوجد رد' : response}',
      );
    }
    return response;
  }

  Future<List<ObdLiveValue>> readLiveData() async {
    _requireEcu();
    const definitions = <({int pid, String name, String unit})>[
      (pid: 0x0C, name: 'Engine RPM', unit: 'rpm'),
      (pid: 0x0D, name: 'Vehicle speed', unit: 'km/h'),
      (pid: 0x05, name: 'Coolant temperature', unit: '°C'),
      (pid: 0x04, name: 'Engine load', unit: '%'),
      (pid: 0x11, name: 'Throttle position', unit: '%'),
      (pid: 0x0F, name: 'Intake air temperature', unit: '°C'),
      (pid: 0x42, name: 'Control module voltage', unit: 'V'),
      (pid: 0x2F, name: 'Fuel level', unit: '%'),
    ];

    final values = <ObdLiveValue>[];
    for (final definition in definitions) {
      if (_supportedPids != null && !_supportedPids!.contains(definition.pid)) {
        values.add(ObdLiveValue(
          pid: definition.pid,
          name: definition.name,
          value: null,
          unit: definition.unit,
        ));
        continue;
      }

      final pidHex = definition.pid.toRadixString(16).padLeft(2, '0').toUpperCase();
      final response = await _sendCommand('01$pidHex');
      final bytes = Obd2Decoder.parsePidResponse(
        response,
        mode: 0x01,
        pid: definition.pid,
        expectedDataBytes: definition.pid == 0x0C || definition.pid == 0x42 ? 2 : 1,
      );
      final value = bytes == null
          ? null
          : Obd2Decoder.decodePidValue(definition.pid, bytes);

      values.add(ObdLiveValue(
        pid: definition.pid,
        name: definition.name,
        value: value,
        unit: definition.unit,
      ));
    }
    return values;
  }

  Future<String?> readVin() async {
    _requireEcu();
    final response = await _sendCommand('0902', timeout: const Duration(seconds: 12));
    return Obd2Decoder.decodeVin(response);
  }

  void _requireEcu() {
    if (!isConnected) {
      throw const ObdEngineException('اتصل بمحول OBD-II أولاً.');
    }
    if (!_ecuResponding) {
      throw const ObdEngineException(
        'المحول متصل، لكن وحدة التحكم في السيارة لا تستجيب. شغّل الإشعال وتحقق من مقبس OBD-II.',
      );
    }
  }

  Future<void> disconnect() async {
    _adapterReady = false;
    _ecuResponding = false;
    _supportedPids = null;
    final pending = _pendingResponse;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(const ObdEngineException('تم إغلاق الاتصال.'));
    }
    _pendingResponse = null;
    await _inputSubscription?.cancel();
    _inputSubscription = null;
    final transport = _transport;
    _transport = null;
    if (transport != null) {
      await transport.close();
    }
  }
}

class ObdEngineException implements Exception {
  const ObdEngineException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Pure response decoders; kept public so they can be unit-tested without
/// an adapter or a vehicle.
class Obd2Decoder {
  Obd2Decoder._();

  static List<int>? parsePidResponse(
    String response, {
    required int mode,
    required int pid,
    required int expectedDataBytes,
  }) {
    final compact = response.toUpperCase().replaceAll(RegExp(r'[^0-9A-F]'), '');
    final pidHex = pid.toRadixString(16).padLeft(2, '0').toUpperCase();
    final prefix = '${(mode + 0x40).toRadixString(16).padLeft(2, '0').toUpperCase()}$pidHex';
    final start = compact.indexOf(prefix);
    if (start < 0) return null;

    final dataStart = start + prefix.length;
    final requiredLength = expectedDataBytes * 2;
    if (compact.length - dataStart < requiredLength) return null;

    final payload = compact.substring(dataStart, dataStart + requiredLength);
    return [
      for (var index = 0; index < payload.length; index += 2)
        int.parse(payload.substring(index, index + 2), radix: 16),
    ];
  }

  static Set<int> decodeSupportedPids(
    List<int> bytes, {
    int firstPid = 1,
  }) {
    if (bytes.length < 4) return <int>{};
    final supported = <int>{};
    for (var offset = 0; offset < 32; offset++) {
      final byteIndex = offset ~/ 8;
      final bitIndex = 7 - (offset % 8);
      if ((bytes[byteIndex] & (1 << bitIndex)) != 0) {
        supported.add(firstPid + offset);
      }
    }
    return supported;
  }

  static double? decodePidValue(int pid, List<int> bytes) {
    if (bytes.isEmpty) return null;
    final a = bytes[0];
    final b = bytes.length > 1 ? bytes[1] : 0;
    switch (pid) {
      case 0x04:
      case 0x11:
      case 0x2F:
        return a * 100.0 / 255.0;
      case 0x05:
      case 0x0F:
        return (a - 40).toDouble();
      case 0x0C:
        return ((a * 256) + b) / 4.0;
      case 0x0D:
        return a.toDouble();
      case 0x42:
        return ((a * 256) + b) / 1000.0;
      default:
        return null;
    }
  }

  static List<ObdTroubleCode> decodeTroubleCodes(
    String response, {
    required bool pending,
  }) {
    final modeHex = pending ? '47' : '43';
    final compact = response.toUpperCase().replaceAll(RegExp(r'[^0-9A-F]'), '');
    final start = compact.indexOf(modeHex);
    if (start < 0) return const [];

    final payload = compact.substring(start + 2);
    final result = <ObdTroubleCode>[];
    for (var index = 0; index + 4 <= payload.length; index += 4) {
      final first = int.tryParse(payload.substring(index, index + 2), radix: 16);
      final second = int.tryParse(payload.substring(index + 2, index + 4), radix: 16);
      if (first == null || second == null || (first == 0 && second == 0)) continue;

      const systems = ['P', 'C', 'B', 'U'];
      final system = systems[(first >> 6) & 0x03];
      final digit2 = (first >> 4) & 0x03;
      final digit3 = first & 0x0F;
      final digit4 = (second >> 4) & 0x0F;
      final digit5 = second & 0x0F;
      final code = '$system$digit2${digit3.toRadixString(16).toUpperCase()}${digit4.toRadixString(16).toUpperCase()}${digit5.toRadixString(16).toUpperCase()}';
      result.add(ObdTroubleCode(code: code, pending: pending));
    }
    return result;
  }

  static String? decodeVin(String response) {
    final compact = response.toUpperCase().replaceAll(RegExp(r'[^0-9A-F]'), '');
    final marker = compact.indexOf('4902');
    if (marker < 0) return null;
    var payload = compact.substring(marker + 4);

    // Remove the ISO-TP sequence byte (01, 02, ...) at the start of each
    // VIN frame when present. ELM327 clones format multi-frame responses
    // differently, so accept a direct 17-character ASCII payload as well.
    if (payload.length >= 36) {
      final cleaned = StringBuffer();
      for (var offset = 0; offset + 2 <= payload.length; offset += 2) {
        final byte = int.parse(payload.substring(offset, offset + 2), radix: 16);
        if (byte >= 0x20 && byte <= 0x7E) cleaned.writeCharCode(byte);
      }
      final candidate = cleaned.toString();
      final vinMatch = RegExp(r'[A-HJ-NPR-Z0-9]{17}').firstMatch(candidate);
      if (vinMatch != null) return vinMatch.group(0);
    }

    // Some adapters return the first frame only; do not invent missing chars.
    final ascii = String.fromCharCodes([
      for (var offset = 0; offset + 2 <= payload.length; offset += 2)
        int.parse(payload.substring(offset, offset + 2), radix: 16),
    ]).replaceAll(RegExp(r'[^A-HJ-NPR-Z0-9]'), '');
    final match = RegExp(r'[A-HJ-NPR-Z0-9]{17}').firstMatch(ascii);
    return match?.group(0);
  }
}
