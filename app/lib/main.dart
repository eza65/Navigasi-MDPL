import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:geolocator/geolocator.dart';

const String serviceUuid = '9f4a1000-7a1b-4cde-9f10-ecab00000001';
const String telemetryUuid = '9f4a1001-7a1b-4cde-9f10-ecab00000001';
const String qnhUuid = '9f4a1002-7a1b-4cde-9f10-ecab00000001';
const String compassCalibrationUuid = '9f4a1003-7a1b-4cde-9f10-ecab00000001';
const String deviceName = 'ESP32-Altimeter';

typedef _QnhDialogResult = ({bool fromAltitude, double value});

void main() => runApp(const AltimeterApp());

class AltimeterApp extends StatelessWidget {
  const AltimeterApp({super.key});

  @override
  Widget build(BuildContext context) {
    const navy = Color(0xFF102A43);
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Altimeter',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF168AAD)),
        scaffoldBackgroundColor: const Color(0xFFF3F7FA),
        appBarTheme: const AppBarTheme(
          backgroundColor: navy,
          foregroundColor: Colors.white,
          centerTitle: false,
        ),
        useMaterial3: true,
      ),
      home: const MonitorPage(),
    );
  }
}

class MonitorPage extends StatefulWidget {
  const MonitorPage({super.key});

  @override
  State<MonitorPage> createState() => _MonitorPageState();
}

class _MonitorPageState extends State<MonitorPage> {
  BluetoothDevice? _device;
  BluetoothCharacteristic? _qnhCharacteristic;
  BluetoothCharacteristic? _compassCalibrationCharacteristic;
  StreamSubscription<List<int>>? _telemetrySubscription;
  StreamSubscription<BluetoothConnectionState>? _connectionSubscription;
  StreamSubscription<Position>? _locationSubscription;

  List<ScanResult> _scanResults = <ScanResult>[];
  bool _scanning = false;
  bool _connected = false;
  String _status = 'Belum terhubung';

  double? _temperatureC;
  double? _pressureHpa;
  double? _altitudeM;
  double? _headingDeg;
  double? _qnhHpa;
  int? _calibration;
  Position? _position;
  String? _locationMessage;

  @override
  void initState() {
    super.initState();
    _startLocationUpdates();
  }

  @override
  void dispose() {
    _telemetrySubscription?.cancel();
    _connectionSubscription?.cancel();
    _locationSubscription?.cancel();
    _device?.disconnect();
    super.dispose();
  }

  Future<void> _startLocationUpdates() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) {
        setState(() => _locationMessage = 'Layanan lokasi HP mati');
        return;
      }

      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        setState(() => _locationMessage = 'Izin lokasi belum diberikan');
        return;
      }

      final current = await Geolocator.getCurrentPosition(
        locationSettings: _gpsLocationSettings(),
      );
      if (mounted) setState(() => _position = current);

      _locationSubscription = Geolocator.getPositionStream(
        locationSettings: _gpsLocationSettings(),
      ).listen((position) {
        if (mounted) setState(() => _position = position);
      }, onError: (Object error) {
        if (mounted) setState(() => _locationMessage = 'Lokasi tidak tersedia');
      });
    } catch (_) {
      if (mounted) setState(() => _locationMessage = 'Gagal membaca lokasi HP');
    }
  }

  LocationSettings _gpsLocationSettings() {
    if (defaultTargetPlatform == TargetPlatform.android) {
      return AndroidSettings(
        accuracy: LocationAccuracy.high,
        distanceFilter: 1,
        useMSLAltitude: true,
      );
    }
    return const LocationSettings(
      accuracy: LocationAccuracy.high,
      distanceFilter: 1,
    );
  }

  Future<void> _scanAndConnect() async {
    if (_scanning) return;
    setState(() {
      _scanning = true;
      _scanResults = <ScanResult>[];
      _status = 'Mencari sensor…';
    });

    Object? scanError;
    final scanSubscription = FlutterBluePlus.onScanResults.listen((results) {
      final matches = results.where((result) {
        final advertisedName = result.advertisementData.advName.trim();
        final platformName = result.device.platformName.trim();
        final hasService = result.advertisementData.serviceUuids.any(
          (uuid) => uuid.str.toLowerCase() == serviceUuid.toLowerCase(),
        );
        return advertisedName == deviceName ||
            platformName == deviceName ||
            hasService;
      }).toList();
      if (mounted) setState(() => _scanResults = matches);
    }, onError: (Object error) {
      scanError = error;
    });
    FlutterBluePlus.cancelWhenScanComplete(scanSubscription);

    try {
      await FlutterBluePlus.startScan(
        timeout: const Duration(seconds: 8),
      );
      await FlutterBluePlus.isScanning.where((value) => !value).first;
    } catch (error) {
      scanError = error;
      if (mounted) {
        setState(() => _status = 'Bluetooth gagal: $error');
      }
    } finally {
      await scanSubscription.cancel();
      if (mounted) setState(() => _scanning = false);
    }

    if (!mounted) return;
    if (_scanResults.isEmpty) {
      final error = scanError;
      setState(() => _status =
          error == null ? 'Sensor tidak ditemukan' : 'Bluetooth gagal: $error');
      _showMessage(error == null
          ? 'ESP32 belum terlihat oleh aplikasi. Pastikan izin Perangkat di sekitar aktif, lalu coba pindai lagi.'
          : 'Pemindaian BLE gagal. Periksa izin Bluetooth/Perangkat di sekitar pada Pengaturan HP.\n\n$error');
      return;
    }
    _showDevicePicker();
  }

  Future<void> _showDevicePicker() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: <Widget>[
            const ListTile(
              title: Text('Pilih sensor'),
              subtitle: Text('ESP32-Altimeter'),
            ),
            ..._scanResults.map((result) => ListTile(
                  leading: const Icon(Icons.sensors),
                  title: Text(result.advertisementData.advName.isNotEmpty
                      ? result.advertisementData.advName
                      : result.device.platformName.isNotEmpty
                          ? result.device.platformName
                          : 'ESP32-Altimeter'),
                  subtitle: Text(result.device.remoteId.str),
                  trailing: Text('${result.rssi} dBm'),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    _connectTo(result.device);
                  },
                )),
          ],
        ),
      ),
    );
  }

  Future<void> _connectTo(BluetoothDevice device) async {
    setState(() {
      _status = 'Menghubungkan…';
      _connected = false;
    });
    await _telemetrySubscription?.cancel();
    await _connectionSubscription?.cancel();
    if (_device != null && _device!.remoteId != device.remoteId) {
      await _device!.disconnect();
    }
    _device = device;

    _connectionSubscription = device.connectionState.listen((state) {
      if (!mounted) return;
      final active = state == BluetoothConnectionState.connected;
      setState(() {
        _connected = active;
        _status = active ? 'Terhubung ke sensor' : 'Koneksi terputus';
      });
    });

    try {
      await device.connect(license: License.nonprofit);
      final services = await device.discoverServices();
      BluetoothCharacteristic? telemetry;
      BluetoothCharacteristic? qnh;
      BluetoothCharacteristic? compassCalibration;
      for (final service in services) {
        if (service.uuid == Guid(serviceUuid)) {
          for (final characteristic in service.characteristics) {
            if (characteristic.uuid == Guid(telemetryUuid))
              telemetry = characteristic;
            if (characteristic.uuid == Guid(qnhUuid)) qnh = characteristic;
            if (characteristic.uuid == Guid(compassCalibrationUuid))
              compassCalibration = characteristic;
          }
        }
      }
      if (telemetry == null || qnh == null || compassCalibration == null) {
        throw Exception('Service sensor tidak sesuai dengan firmware.');
      }

      _qnhCharacteristic = qnh;
      _compassCalibrationCharacteristic = compassCalibration;
      final qnhBytes = await qnh.read();
      if (qnhBytes.length >= 4) {
        final data = ByteData.sublistView(Uint8List.fromList(qnhBytes));
        setState(() => _qnhHpa = data.getFloat32(0, Endian.little));
      }
      await telemetry.setNotifyValue(true);
      _telemetrySubscription =
          telemetry.onValueReceived.listen(_decodeTelemetry);
      device.cancelWhenDisconnected(_telemetrySubscription!);
      setState(() {
        _connected = true;
        _status = 'Terhubung ke sensor';
      });
    } catch (error) {
      setState(() {
        _connected = false;
        _status = 'Gagal terhubung: $error';
      });
      await device.disconnect();
    }
  }

  void _decodeTelemetry(List<int> bytes) {
    if (bytes.length < 13) return;
    final data = ByteData.sublistView(Uint8List.fromList(bytes));
    setState(() {
      _temperatureC = data.getInt16(0, Endian.little) / 100.0;
      _pressureHpa = data.getUint32(2, Endian.little) / 100.0;
      final headingRaw = data.getUint16(6, Endian.little);
      _headingDeg = headingRaw == 0xFFFF ? null : headingRaw / 100.0;
      _altitudeM = data.getInt32(8, Endian.little) / 100.0;
      _calibration = data.getUint8(12);
    });
  }

  Future<void> _writeQnh(double value) async {
    if (!value.isFinite || value < 800 || value > 1100) {
      _showMessage('Nilai QNH harus antara 800 dan 1100 hPa.');
      return;
    }
    final characteristic = _qnhCharacteristic;
    if (characteristic == null || !_connected) {
      _showMessage('Hubungkan sensor sebelum mengubah QNH.');
      return;
    }
    final bytes = ByteData(4)..setFloat32(0, value, Endian.little);
    try {
      await characteristic.write(bytes.buffer.asUint8List());
      if (!mounted) return;
      setState(() => _qnhHpa = value);
      _showMessage('QNH disimpan: ${value.toStringAsFixed(2)} hPa');
    } catch (error) {
      _showMessage('Gagal menyimpan QNH: $error');
    }
  }

  Future<void> _startCompassCalibration() async {
    final characteristic = _compassCalibrationCharacteristic;
    if (characteristic == null || !_connected) {
      _showMessage('Hubungkan sensor sebelum mengkalibrasi kompas.');
      return;
    }
    try {
      await characteristic.write(<int>[1]);
      _showMessage('Letakkan alat mendatar dan putar penuh selama 30 detik.');
    } catch (error) {
      _showMessage('Gagal memulai kalibrasi kompas: $error');
    }
  }

  Future<void> _calibrateFromKnownAltitude(double knownAltitude) async {
    final pressure = _pressureHpa;
    if (pressure == null || !pressure.isFinite || pressure <= 0) {
      _showMessage('Tunggu sampai data tekanan sensor diterima.');
      return;
    }
    if (!knownAltitude.isFinite) {
      _showMessage('Ketinggian acuan tidak valid.');
      return;
    }
    final base = 1.0 - knownAltitude / 44330.0;
    if (base <= 0) {
      _showMessage('Ketinggian acuan tidak valid.');
      return;
    }
    final calculatedQnh = pressure / math.pow(base, 5.255);
    await _writeQnh(calculatedQnh);
  }

  Future<void> _showQnhDialog() async {
    final qnhController = TextEditingController(
      text: (_qnhHpa ?? 1013.25).toStringAsFixed(2),
    );
    final altitudeController = TextEditingController();
    _QnhDialogResult? result;
    try {
      result = await showDialog<_QnhDialogResult>(
        context: context,
        builder: (dialogContext) {
          String? validationMessage;
          return StatefulBuilder(
            builder: (dialogContext, setDialogState) => AlertDialog(
              title: const Text('Kalibrasi QNH'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  TextField(
                    controller: qnhController,
                    keyboardType:
                        const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(
                      labelText: 'QNH manual',
                      suffixText: 'hPa',
                    ),
                  ),
                  const SizedBox(height: 14),
                  TextField(
                    controller: altitudeController,
                    keyboardType: const TextInputType.numberWithOptions(
                        decimal: true, signed: true),
                    decoration: const InputDecoration(
                      labelText: 'Atau ketinggian acuan yang diketahui',
                      suffixText: 'm',
                    ),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Metode ketinggian acuan menghitung QNH dari tekanan sensor saat ini.',
                    style: TextStyle(fontSize: 12, color: Colors.black54),
                  ),
                  if (validationMessage != null) ...<Widget>[
                    const SizedBox(height: 8),
                    Text(
                      validationMessage!,
                      style: const TextStyle(color: Colors.red),
                    ),
                  ],
                ],
              ),
              actions: <Widget>[
                TextButton(
                  onPressed: () => Navigator.pop(dialogContext),
                  child: const Text('Batal'),
                ),
                TextButton(
                  onPressed: () {
                    final value = double.tryParse(
                        qnhController.text.replaceAll(',', '.'));
                    if (value == null ||
                        !value.isFinite ||
                        value < 800 ||
                        value > 1100) {
                      setDialogState(() => validationMessage =
                          'Masukkan QNH antara 800 dan 1100 hPa.');
                      return;
                    }
                    Navigator.pop(
                      dialogContext,
                      (fromAltitude: false, value: value),
                    );
                  },
                  child: const Text('Simpan QNH'),
                ),
                FilledButton(
                  onPressed: () {
                    final value = double.tryParse(
                        altitudeController.text.replaceAll(',', '.'));
                    if (value == null) {
                      setDialogState(() => validationMessage =
                          'Masukkan ketinggian acuan yang valid.');
                      return;
                    }
                    Navigator.pop(
                      dialogContext,
                      (fromAltitude: true, value: value),
                    );
                  },
                  child: const Text('Hitung QNH'),
                ),
              ],
            ),
          );
        },
      );
    } finally {
      qnhController.dispose();
      altitudeController.dispose();
    }

    if (!mounted || result == null) return;
    if (result.fromAltitude) {
      await _calibrateFromKnownAltitude(result.value);
    } else {
      await _writeQnh(result.value);
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  String _cardinal(double? heading) {
    if (heading == null) return '—';
    const directions = <String>[
      'U',
      'U-TL',
      'TL',
      'T-TL',
      'T',
      'T-TG',
      'TG',
      'S-TG',
      'S',
      'S-BD',
      'BD',
      'B-BD',
      'B',
      'B-BL',
      'BL',
      'U-BL',
    ];
    final index = (((heading + 11.25) % 360) / 22.5).floor();
    return directions[index % directions.length];
  }

  String _calibrationLabel() {
    final value = _calibration;
    if (value == null) return 'Belum ada data';
    if ((value & 0x02) != 0) return 'Kalibrasi kompas sedang berjalan';
    if ((value & 0x04) == 0) return 'HMC5883 tidak terbaca';
    if ((value & 0x01) != 0) return 'HMC5883L terkalibrasi';
    return 'HMC5883L belum dikalibrasi';
  }

  @override
  Widget build(BuildContext context) {
    final heading = _headingDeg;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Altimeter & Kompas'),
        actions: <Widget>[
          IconButton(
            tooltip: 'Kalibrasi QNH',
            onPressed: _showQnhDialog,
            icon: const Icon(Icons.tune),
          ),
        ],
      ),
      body: SafeArea(
        child: RefreshIndicator(
          onRefresh: _startLocationUpdates,
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: <Widget>[
              _connectionCard(),
              const SizedBox(height: 12),
              Row(
                children: <Widget>[
                  Expanded(
                      child: _metricCard('Suhu', _format(_temperatureC, 1),
                          '°C', Icons.thermostat)),
                  const SizedBox(width: 10),
                  Expanded(
                      child: _metricCard('Tekanan', _format(_pressureHpa, 2),
                          'hPa', Icons.speed)),
                ],
              ),
              const SizedBox(height: 10),
              _metricCard('Ketinggian barometrik', _format(_altitudeM, 1),
                  'mdpl', Icons.terrain),
              const SizedBox(height: 12),
              _compassCard(heading),
              const SizedBox(height: 12),
              _locationCard(),
              const SizedBox(height: 12),
              Card(
                child: ListTile(
                  leading: const Icon(Icons.tune),
                  title: const Text('Kalibrasi QNH'),
                  subtitle: Text(_qnhHpa == null
                      ? 'Belum menerima nilai dari sensor'
                      : '${_qnhHpa!.toStringAsFixed(2)} hPa · tersimpan di ESP32'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: _showQnhDialog,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                'MDPL dihitung dari tekanan udara dan QNH. Nilai dapat berubah saat cuaca berubah.',
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: Colors.black54),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _connectionCard() {
    return Card(
      color: _connected ? const Color(0xFFE8F6EF) : Colors.white,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Row(
          children: <Widget>[
            Icon(_connected ? Icons.bluetooth_connected : Icons.bluetooth,
                color: _connected ? Colors.green : Colors.blueGrey),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(_status,
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                  Text(_connected ? deviceName : 'BLE sensor ESP32',
                      style:
                          const TextStyle(fontSize: 12, color: Colors.black54)),
                ],
              ),
            ),
            FilledButton.tonal(
              onPressed: _scanning
                  ? null
                  : (_connected
                      ? () => _device?.disconnect()
                      : _scanAndConnect),
              child: Text(_scanning
                  ? 'Mencari…'
                  : (_connected ? 'Putus' : 'Hubungkan')),
            ),
          ],
        ),
      ),
    );
  }

  Widget _metricCard(String title, String value, String unit, IconData icon) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(icon, size: 21, color: const Color(0xFF168AAD)),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.black54, fontSize: 13),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: <Widget>[
                Expanded(
                  child: FittedBox(
                    alignment: Alignment.centerLeft,
                    fit: BoxFit.scaleDown,
                    child: Text(
                      value,
                      maxLines: 1,
                      softWrap: false,
                      style: const TextStyle(
                          fontSize: 25, fontWeight: FontWeight.w700),
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Text(unit,
                    style:
                        const TextStyle(fontSize: 12, color: Colors.black54)),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _compassCard(double? heading) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
        child: Column(
          children: <Widget>[
            const Align(
              alignment: Alignment.centerLeft,
              child: Text('Arah mata angin',
                  style: TextStyle(fontWeight: FontWeight.w700)),
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: 176,
              height: 176,
              child: Stack(
                alignment: Alignment.center,
                children: <Widget>[
                  Container(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border:
                          Border.all(color: const Color(0xFFB9CBD8), width: 2),
                      color: const Color(0xFFF8FBFD),
                    ),
                  ),
                  const Align(
                      alignment: Alignment.topCenter,
                      child: Padding(
                          padding: EdgeInsets.only(top: 10),
                          child: Text('U',
                              style: TextStyle(
                                  fontWeight: FontWeight.bold,
                                  color: Colors.red)))),
                  const Align(
                      alignment: Alignment.centerRight,
                      child: Padding(
                          padding: EdgeInsets.only(right: 10),
                          child: Text('T'))),
                  const Align(
                      alignment: Alignment.bottomCenter,
                      child: Padding(
                          padding: EdgeInsets.only(bottom: 10),
                          child: Text('S'))),
                  const Align(
                      alignment: Alignment.centerLeft,
                      child: Padding(
                          padding: EdgeInsets.only(left: 10),
                          child: Text('B'))),
                  if (heading != null)
                    Transform.rotate(
                      angle: heading * math.pi / 180,
                      child: const Icon(Icons.navigation,
                          size: 72, color: Color(0xFF168AAD)),
                    )
                  else
                    const Icon(Icons.navigation,
                        size: 72, color: Colors.black26),
                  Container(
                    width: 8,
                    height: 8,
                    decoration: const BoxDecoration(
                        color: Color(0xFF102A43), shape: BoxShape.circle),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 4),
            Text(
              heading == null
                  ? '—'
                  : '${_cardinal(heading)}  ${heading.toStringAsFixed(1)}°',
              style: const TextStyle(fontSize: 23, fontWeight: FontWeight.w700),
            ),
            Text(_calibrationLabel(),
                style: const TextStyle(fontSize: 12, color: Colors.black54)),
            const Text('Utara magnetik',
                style: TextStyle(fontSize: 11, color: Colors.black45)),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: _connected ? _startCompassCalibration : null,
              icon: const Icon(Icons.explore),
              label: const Text('Kalibrasi kompas'),
            ),
            const Text(
              'Jaga alat tetap mendatar dan jauhkan dari magnet/logam.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 11, color: Colors.black45),
            ),
          ],
        ),
      ),
    );
  }

  Widget _locationCard() {
    final position = _position;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Row(
              children: <Widget>[
                Icon(Icons.my_location, color: Color(0xFF168AAD)),
                SizedBox(width: 10),
                Text('Lokasi HP',
                    style: TextStyle(fontWeight: FontWeight.w700)),
              ],
            ),
            const SizedBox(height: 12),
            if (position == null)
              Text(_locationMessage ?? 'Menunggu koordinat…',
                  style: const TextStyle(color: Colors.black54))
            else ...<Widget>[
              _coordinateRow('Latitude', position.latitude),
              const SizedBox(height: 7),
              _coordinateRow('Longitude', position.longitude),
              const SizedBox(height: 7),
              if (position.altitude.isFinite)
                _coordinateRow(
                  'Elevasi GPS',
                  position.altitude,
                  fractionDigits: 1,
                  unit: 'm dpl',
                )
              else
                const Text('Elevasi GPS tidak tersedia'),
              const SizedBox(height: 7),
              Text('Akurasi ±${position.accuracy.toStringAsFixed(0)} m',
                  style: const TextStyle(fontSize: 12, color: Colors.black54)),
              const SizedBox(height: 4),
              const Text(
                'Elevasi GPS HP adalah perkiraan; akurasinya bergantung pada sinyal satelit.',
                style: TextStyle(fontSize: 11, color: Colors.black45),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _coordinateRow(
    String title,
    double value, {
    int fractionDigits = 6,
    String? unit,
  }) {
    return Row(
      children: <Widget>[
        SizedBox(
            width: 82,
            child: Text(title, style: const TextStyle(color: Colors.black54))),
        Expanded(
            child: SelectableText(
                '${value.toStringAsFixed(fractionDigits)}${unit == null ? '' : ' $unit'}',
                style: const TextStyle(fontWeight: FontWeight.w600))),
      ],
    );
  }

  String _format(double? value, int decimals) =>
      value == null ? '—' : value.toStringAsFixed(decimals);
}
