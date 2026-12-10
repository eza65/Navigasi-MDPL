# Altimeter ESP32 — rancangan dan implementasi awal

Proyek ini menggabungkan ESP32, BMP280, dan HMC5883. ESP32 mengirim suhu, tekanan, ketinggian barometrik, arah kompas, dan status kalibrasi ke aplikasi HP melalui BLE. Aplikasi mengambil koordinat dari GPS/lokasi HP dan menyediakan menu pengaturan QNH serta kalibrasi kompas.

## Rancangan sistem

```mermaid
flowchart LR
    BMP[BMP280: suhu + tekanan] -->|I2C| ESP[ESP32]
    HMC[HMC5883: medan magnet X/Y/Z] -->|I2C| ESP
    ESP -->|BLE GATT: notifikasi 1 detik| APP[Aplikasi Flutter]
    GPS[GPS/lokasi HP] --> APP
    APP -->|QNH: BLE write| ESP
```

## Komponen prototipe

| Komponen | Fungsi |
|---|---|
| ESP32 DevKit V1 / ESP32-WROOM-32 | Membaca sensor dan BLE |
| BMP280 breakout | Suhu dan tekanan udara |
| HMC5883L atau QMC5883L breakout | Magnetometer 3 sumbu untuk menghitung heading |
| Kabel jumper | Sambungan I2C dan catu daya |
| Baterai USB atau power bank | Catu daya prototipe |

HMC5883L/QMC5883L adalah magnetometer, bukan IMU. Firmware ini menghitung heading dari sumbu X/Y dan mengasumsikan papan sensor dijaga mendatar. Jika alat sering dimiringkan saat digunakan, tambahkan akselerometer dan gunakan kompensasi tilt. Sensor juga perlu dikalibrasi setelah dipasang pada casing karena logam, baterai, atau arus dari kabel dapat mengubah pembacaan medan magnet.

## Sambungan kabel

Keduanya menggunakan I2C yang sama. Contoh berikut untuk ESP32 DevKit V1; pin I2C dapat berbeda pada board lain.

| ESP32 | BMP280 | HMC5883L/QMC5883L |
|---|---|---|
| 3V3 | VCC/VIN (cek spesifikasi breakout) | VCC/VIN (cek spesifikasi breakout) |
| GND | GND | GND |
| GPIO 21 / SDA | SDA | SDA |
| GPIO 22 / SCL | SCL | SCL |

Gunakan level logika 3.3 V. BMP280 biasanya muncul pada alamat I2C `0x76` atau `0x77`; firmware mencoba keduanya. HMC5883L memakai alamat I2C 7-bit `0x1E` dan ID `H43`, sedangkan QMC5883L memakai alamat `0x0D`, ID register `0xFF`, dan susunan register data yang berbeda. Firmware mendeteksi dan membaca kedua jenis sensor.

Jauhkan HMC5883 dari speaker, magnet, motor, kabel berarus besar, dan logam bermagnet. Jangan menutup lubang tekanan BMP280 dengan bahan kedap udara. Beri ventilasi kecil pada casing, tetapi lindungi sensor dari air dan debu.

## Perhitungan ketinggian dan QNH

Firmware menghitung ketinggian barometrik dari tekanan setempat `P` dan QNH:

```text
altitude_m = 44330 × (1 − (P_hPa / QNH_hPa)^0.19029495)
```

QNH awal diset ke `1013.25 hPa` dan disimpan di memori ESP32. Dari aplikasi, pengguna dapat:

1. memasukkan nilai QNH langsung; atau
2. memasukkan ketinggian acuan yang diketahui. Aplikasi memakai tekanan BMP280 saat itu untuk menghitung QNH:

```text
QNH_hPa = P_hPa / (1 − known_altitude_m / 44330)^5.255
```

QNH berubah mengikuti cuaca, sehingga sebaiknya diperbarui untuk waktu/lokasi pengukuran. Ketinggian ini adalah perkiraan barometrik; perubahan cuaca dapat membuat hasil bergeser walaupun posisi tidak berubah. Tekanan aktual yang tampil tetap tekanan yang dibaca sensor, bukan tekanan yang telah direduksi ke permukaan laut.

## Protokol BLE yang dipakai

Nama perangkat: `ESP32-Altimeter`.

| Elemen GATT | UUID | Akses | Isi |
|---|---|---|---|
| Service | `9f4a1000-7a1b-4cde-9f10-ecab00000001` | — | Service sensor |
| Telemetry | `9f4a1001-7a1b-4cde-9f10-ecab00000001` | Read + Notify | Paket biner 13 byte, notifikasi tiap 1 detik |
| QNH | `9f4a1002-7a1b-4cde-9f10-ecab00000001` | Read + Write | Float32 little-endian dalam hPa |
| Kalibrasi kompas | `9f4a1003-7a1b-4cde-9f10-ecab00000001` | Write | Tulis byte `0x01` untuk memulai kalibrasi 30 detik |

Paket Telemetry, semua integer little-endian:

| Byte | Tipe | Isi |
|---:|---|---|
| 0–1 | int16 | Suhu °C × 100 |
| 2–5 | uint32 | Tekanan Pa |
| 6–7 | uint16 | Heading derajat × 100, 0–35999; `0xFFFF` jika data kompas tidak valid |
| 8–11 | int32 | Ketinggian meter × 100 |
| 12 | uint8 | Status HMC: bit 0 = kalibrasi tersimpan, bit 1 = kalibrasi sedang berjalan, bit 2 = sampel sensor valid |

Heading yang dikirim adalah arah terhadap **utara magnetik**. Koreksi deklinasi untuk utara geografis belum diterapkan. Saat pertama kali digunakan, buka kartu kompas di aplikasi dan tekan **Kalibrasi kompas**. Letakkan alat mendatar, putar penuh perlahan selama 30 detik, dan jauhkan dari benda logam atau magnet. Nilai offset dan skala X/Y tersimpan di ESP32. Kalibrasi ini merupakan kompensasi 2D, bukan tilt compensation. Jika heading berputar terbalik, ubah `HEADING_SIGN` menjadi `-1`; jika sudutnya memiliki selisih tetap, sesuaikan `HEADING_OFFSET_DEG`.

## Firmware ESP32

1. Buka Arduino IDE dan pasang board package **esp32 by Espressif Systems**.
2. Pasang library **Adafruit BMP280 Library**, **Adafruit Unified Sensor**, dan **NimBLE-Arduino**. Pembacaan HMC5883 memakai I2C langsung, jadi tidak memerlukan library kompas tambahan.
3. Buka `firmware/altimeter_esp32.ino`.
4. Pilih board ESP32 yang sesuai dan port serial, lalu unggah.
5. Buka Serial Monitor pada 115200 baud untuk melihat hasil pembacaan sensor.

## Aplikasi Flutter

Folder `app/` berisi `pubspec.yaml` dan sumber `lib/main.dart`. Buat kerangka aplikasi Flutter Android/iOS terlebih dahulu, lalu salin kedua berkas itu ke kerangka tersebut:

```powershell
flutter create --platforms=android,ios altimeter_app
Copy-Item .\app\pubspec.yaml .\altimeter_app\pubspec.yaml -Force
Copy-Item .\app\lib\main.dart .\altimeter_app\lib\main.dart -Force
Set-Location .\altimeter_app
flutter pub get
flutter run
```

Tambahkan izin berikut ke `android/app/src/main/AndroidManifest.xml` sebagai anak dari `<manifest>`:

```xml
<uses-feature android:name="android.hardware.bluetooth_le" android:required="false" />
<uses-permission android:name="android.permission.BLUETOOTH_SCAN" android:usesPermissionFlags="neverForLocation" />
<uses-permission android:name="android.permission.BLUETOOTH_CONNECT" />
<uses-permission android:name="android.permission.BLUETOOTH" android:maxSdkVersion="30" />
<uses-permission android:name="android.permission.BLUETOOTH_ADMIN" android:maxSdkVersion="30" />
<uses-permission android:name="android.permission.ACCESS_FINE_LOCATION" />
<uses-permission android:name="android.permission.ACCESS_COARSE_LOCATION" />
```

Pastikan `minSdk` Android minimal 21. Untuk iOS, tambahkan ke `ios/Runner/Info.plist` di dalam `<dict>`:

```xml
<key>NSBluetoothAlwaysUsageDescription</key>
<string>Aplikasi menggunakan Bluetooth untuk menerima data sensor ESP32.</string>
<key>NSLocationWhenInUseUsageDescription</key>
<string>Aplikasi menggunakan lokasi HP untuk menampilkan latitude dan longitude.</string>
```

Jalankan aplikasi, izinkan Bluetooth dan lokasi, tekan **Hubungkan sensor**, lalu pilih `ESP32-Altimeter`. Menu **Kalibrasi QNH** tersedia di ikon pengaturan.

## Batasan tahap awal

- Belum diuji pada perangkat fisik; sambungan I2C, arah sumbu papan, dan kalibrasi kompas harus dicocokkan dengan modul yang dipakai.
- Kode aplikasi memerlukan kerangka Flutter hasil `flutter create`; berkas platform Android/iOS dijelaskan di atas.
- BMP280 mengukur tekanan setempat; MDPL adalah hasil perhitungan barometrik dan bukan pengukuran GPS.
- Aplikasi mengambil koordinat dari HP. Akurasi dan pembaruan lokasi bergantung pada izin, sinyal satelit, dan layanan lokasi HP.
- Nilai QNH belum diambil otomatis dari internet.
- Heading HMC5883L/QMC5883L hanya dikompensasi pada bidang datar. Jika casing dipasang dengan sumbu X/Y berbeda dari rancangan, sesuaikan `HEADING_OFFSET_DEG` di sketch setelah membandingkan dengan utara magnetik.
- Firmware mendukung HMC5883L pada `0x1E` dan QMC5883L pada `0x0D`; setelah unggah, lakukan kalibrasi kompas dari aplikasi.
