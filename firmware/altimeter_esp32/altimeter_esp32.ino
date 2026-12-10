#include <Arduino.h>
#include <Wire.h>
#include <Preferences.h>
#include <Adafruit_BMP280.h>
#include <NimBLEDevice.h>
#include <math.h>
#include <string>

// Contoh pin untuk ESP32 DevKit V1.
static constexpr int I2C_SDA = 21;
static constexpr int I2C_SCL = 22;
static constexpr uint8_t QMC5883_ADDRESS = 0x0D;
static constexpr uint8_t HMC5883_ADDRESS = 0x1E;
static constexpr float DEFAULT_QNH_HPA = 1013.25f;
// Sesuaikan setelah memasang sensor dan membandingkan arah pada utara magnetik.
static constexpr float HEADING_OFFSET_DEG = 0.0f;
// Ubah menjadi -1 jika arah heading berputar terbalik karena orientasi modul.
static constexpr float HEADING_SIGN = 1.0f;

static const char *DEVICE_NAME = "ESP32-Altimeter";
static const char *SERVICE_UUID = "9f4a1000-7a1b-4cde-9f10-ecab00000001";
static const char *TELEMETRY_UUID = "9f4a1001-7a1b-4cde-9f10-ecab00000001";
static const char *QNH_UUID = "9f4a1002-7a1b-4cde-9f10-ecab00000001";
static const char *COMPASS_CAL_UUID = "9f4a1003-7a1b-4cde-9f10-ecab00000001";

Adafruit_BMP280 bmp;
Preferences preferences;

NimBLECharacteristic *telemetryCharacteristic = nullptr;
NimBLECharacteristic *qnhCharacteristic = nullptr;
NimBLECharacteristic *compassCalibrationCharacteristic = nullptr;

float qnhHpa = DEFAULT_QNH_HPA;
float magOffsetX = 0.0f;
float magOffsetY = 0.0f;
float magScaleX = 1.0f;
float magScaleY = 1.0f;
bool bmpReady = false;
bool compassReady = false;
bool compassCalibrated = false;
bool calibrationRunning = false;
enum class CompassModel : uint8_t { None, Hmc5883, Qmc5883 };
CompassModel compassModel = CompassModel::None;
volatile bool calibrationRequested = false;
uint32_t calibrationStartMs = 0;
uint32_t lastSampleMs = 0;
uint32_t lastMagSampleMs = 0;
float latestHeadingDeg = 0.0f;
bool latestMagSampleValid = false;

int16_t calibrationMinX = INT16_MAX;
int16_t calibrationMaxX = INT16_MIN;
int16_t calibrationMinY = INT16_MAX;
int16_t calibrationMaxY = INT16_MIN;

static void writeFloatLe(uint8_t *dst, float value) {
  memcpy(dst, &value, sizeof(value));
}

static void writeU16Le(uint8_t *dst, uint16_t value) {
  dst[0] = static_cast<uint8_t>(value & 0xFF);
  dst[1] = static_cast<uint8_t>((value >> 8) & 0xFF);
}

static void writeU32Le(uint8_t *dst, uint32_t value) {
  dst[0] = static_cast<uint8_t>(value & 0xFF);
  dst[1] = static_cast<uint8_t>((value >> 8) & 0xFF);
  dst[2] = static_cast<uint8_t>((value >> 16) & 0xFF);
  dst[3] = static_cast<uint8_t>((value >> 24) & 0xFF);
}

static void writeI32Le(uint8_t *dst, int32_t value) {
  writeU32Le(dst, static_cast<uint32_t>(value));
}

static bool writeMagRegister(uint8_t address, uint8_t reg, uint8_t value) {
  Wire.beginTransmission(address);
  Wire.write(reg);
  Wire.write(value);
  return Wire.endTransmission() == 0;
}

static bool readMagRegisters(uint8_t address, uint8_t startReg, uint8_t *data,
                             size_t length) {
  Wire.beginTransmission(address);
  Wire.write(startReg);
  if (Wire.endTransmission(false) != 0) return false;
  const uint8_t received = Wire.requestFrom(address, static_cast<uint8_t>(length));
  if (received != length) return false;
  for (size_t i = 0; i < length; ++i) data[i] = Wire.read();
  return true;
}

static bool beginHmc5883() {
  uint8_t id[3] = {0, 0, 0};
  if (!readMagRegisters(HMC5883_ADDRESS, 0x0A, id, sizeof(id))) return false;
  // ID resmi HMC5883L adalah karakter ASCII H43. Ini membantu mendeteksi
  // breakout bertuliskan HMC5883 yang sebenarnya memakai QMC5883L.
  if (id[0] != 'H' || id[1] != '4' || id[2] != '3') return false;

  // Rata-rata 8 sampel, output 15 Hz, continuous measurement, gain ±1.3 gauss.
  return writeMagRegister(HMC5883_ADDRESS, 0x00, 0x70) &&
         writeMagRegister(HMC5883_ADDRESS, 0x01, 0x20) &&
         writeMagRegister(HMC5883_ADDRESS, 0x02, 0x00);
}

static bool beginQmc5883() {
  uint8_t chipId = 0;
  if (!readMagRegisters(QMC5883_ADDRESS, 0x0D, &chipId, 1) || chipId != 0xFF) {
    return false;
  }

  // Soft reset, lalu set/reset period dan pengukuran kontinu 50 Hz, ±8 gauss.
  if (!writeMagRegister(QMC5883_ADDRESS, 0x0A, 0x80)) return false;
  delay(10);
  return writeMagRegister(QMC5883_ADDRESS, 0x0B, 0x01) &&
         writeMagRegister(QMC5883_ADDRESS, 0x09, 0x15);
}

static bool beginCompass() {
  if (beginQmc5883()) {
    compassModel = CompassModel::Qmc5883;
    Serial.println("Kompas QMC5883L terdeteksi di I2C 0x0D.");
    return true;
  }
  if (beginHmc5883()) {
    compassModel = CompassModel::Hmc5883;
    Serial.println("Kompas HMC5883L terdeteksi di I2C 0x1E.");
    return true;
  }
  compassModel = CompassModel::None;
  return false;
}

static bool readHmcRaw(int16_t &x, int16_t &y, int16_t &z) {
  uint8_t status = 0;
  if (!readMagRegisters(HMC5883_ADDRESS, 0x09, &status, 1) ||
      (status & 0x01) == 0) {
    return false;
  }

  uint8_t bytes[6];
  if (!readMagRegisters(HMC5883_ADDRESS, 0x03, bytes, sizeof(bytes))) return false;
  // Urutan register chip adalah X, Z, Y; setiap sumbu MSB lebih dahulu.
  x = static_cast<int16_t>((static_cast<uint16_t>(bytes[0]) << 8) | bytes[1]);
  z = static_cast<int16_t>((static_cast<uint16_t>(bytes[2]) << 8) | bytes[3]);
  y = static_cast<int16_t>((static_cast<uint16_t>(bytes[4]) << 8) | bytes[5]);
  (void)z;
  // -4096 menandakan overflow untuk gain yang dipilih.
  return x != -4096 && y != -4096;
}

static bool readQmcRaw(int16_t &x, int16_t &y, int16_t &z) {
  uint8_t status = 0;
  if (!readMagRegisters(QMC5883_ADDRESS, 0x06, &status, 1) ||
      (status & 0x01) == 0 || (status & 0x02) != 0) {
    return false;
  }

  uint8_t bytes[6];
  if (!readMagRegisters(QMC5883_ADDRESS, 0x00, bytes, sizeof(bytes))) return false;
  // QMC5883L menyimpan X, Y, Z dalam urutan little-endian.
  x = static_cast<int16_t>(static_cast<uint16_t>(bytes[0]) |
                           (static_cast<uint16_t>(bytes[1]) << 8));
  y = static_cast<int16_t>(static_cast<uint16_t>(bytes[2]) |
                           (static_cast<uint16_t>(bytes[3]) << 8));
  z = static_cast<int16_t>(static_cast<uint16_t>(bytes[4]) |
                           (static_cast<uint16_t>(bytes[5]) << 8));
  return true;
}

static bool readCompassRaw(int16_t &x, int16_t &y, int16_t &z) {
  if (compassModel == CompassModel::Qmc5883) return readQmcRaw(x, y, z);
  if (compassModel == CompassModel::Hmc5883) return readHmcRaw(x, y, z);
  return false;
}

static const char *compassModelName() {
  switch (compassModel) {
    case CompassModel::Hmc5883: return "HMC5883L";
    case CompassModel::Qmc5883: return "QMC5883L";
    default: return "tidak siap";
  }
}

static void loadCompassCalibration() {
  compassCalibrated = preferences.getBool("mag_ok", false);
  if (!compassCalibrated) return;
  magOffsetX = preferences.getFloat("mag_ox", 0.0f);
  magOffsetY = preferences.getFloat("mag_oy", 0.0f);
  magScaleX = preferences.getFloat("mag_sx", 1.0f);
  magScaleY = preferences.getFloat("mag_sy", 1.0f);
  if (!isfinite(magOffsetX) || !isfinite(magOffsetY) ||
      !isfinite(magScaleX) || !isfinite(magScaleY) ||
      magScaleX < 0.1f || magScaleX > 10.0f ||
      magScaleY < 0.1f || magScaleY > 10.0f) {
    compassCalibrated = false;
    magOffsetX = magOffsetY = 0.0f;
    magScaleX = magScaleY = 1.0f;
  }
}

static void startCompassCalibration() {
  calibrationMinX = INT16_MAX;
  calibrationMaxX = INT16_MIN;
  calibrationMinY = INT16_MAX;
  calibrationMaxY = INT16_MIN;
  calibrationStartMs = millis();
  calibrationRunning = true;
  Serial.println("Kalibrasi kompas dimulai: putar alat mendatar selama 30 detik.");
}

static void finishCompassCalibration() {
  calibrationRunning = false;
  const float radiusX = (calibrationMaxX - calibrationMinX) / 2.0f;
  const float radiusY = (calibrationMaxY - calibrationMinY) / 2.0f;
  const float centerX = (calibrationMaxX + calibrationMinX) / 2.0f;
  const float centerY = (calibrationMaxY + calibrationMinY) / 2.0f;

  if (radiusX < 30.0f || radiusY < 30.0f) {
    Serial.println("Kalibrasi gagal: putaran belum mencakup arah yang cukup.");
    return;
  }

  const float averageRadius = (radiusX + radiusY) / 2.0f;
  magOffsetX = centerX;
  magOffsetY = centerY;
  magScaleX = averageRadius / radiusX;
  magScaleY = averageRadius / radiusY;
  compassCalibrated = true;

  preferences.putFloat("mag_ox", magOffsetX);
  preferences.putFloat("mag_oy", magOffsetY);
  preferences.putFloat("mag_sx", magScaleX);
  preferences.putFloat("mag_sy", magScaleY);
  preferences.putBool("mag_ok", true);
  Serial.printf("Kalibrasi tersimpan. Offset X/Y=%.1f/%.1f, scale X/Y=%.3f/%.3f\n",
                magOffsetX, magOffsetY, magScaleX, magScaleY);
}

static void updateCompass() {
  const uint32_t now = millis();
  if (now - lastMagSampleMs < 70) return;
  lastMagSampleMs = now;

  int16_t rawX = 0, rawY = 0, rawZ = 0;
  if (!readCompassRaw(rawX, rawY, rawZ)) {
    latestMagSampleValid = false;
    return;
  }
  latestMagSampleValid = true;

  if (calibrationRunning) {
    calibrationMinX = min(calibrationMinX, rawX);
    calibrationMaxX = max(calibrationMaxX, rawX);
    calibrationMinY = min(calibrationMinY, rawY);
    calibrationMaxY = max(calibrationMaxY, rawY);
    if (now - calibrationStartMs >= 30000) finishCompassCalibration();
  }

  const float correctedX = (rawX - magOffsetX) * magScaleX;
  const float correctedY = (rawY - magOffsetY) * magScaleY;
  float heading = atan2f(correctedY, correctedX) * 180.0f / PI * HEADING_SIGN + HEADING_OFFSET_DEG;
  heading = fmodf(heading, 360.0f);
  if (heading < 0.0f) heading += 360.0f;
  latestHeadingDeg = heading;
}

static float altitudeMeters(float pressureHpa, float seaLevelHpa) {
  if (pressureHpa <= 0.0f || seaLevelHpa <= 0.0f) return 0.0f;
  return 44330.0f * (1.0f - powf(pressureHpa / seaLevelHpa, 0.19029495f));
}

class QnhCallbacks final : public NimBLECharacteristicCallbacks {
  void onWrite(NimBLECharacteristic *characteristic, NimBLEConnInfo &connInfo) override {
    (void)connInfo;
    const std::string raw = characteristic->getValue();
    if (raw.size() != sizeof(float)) return;

    float candidate = 0.0f;
    memcpy(&candidate, raw.data(), sizeof(candidate));
    if (!isfinite(candidate) || candidate < 800.0f || candidate > 1100.0f) {
      Serial.println("QNH ditolak: nilai harus 800–1100 hPa.");
      return;
    }

    qnhHpa = candidate;
    preferences.putFloat("qnh", qnhHpa);
    uint8_t encoded[sizeof(float)];
    writeFloatLe(encoded, qnhHpa);
    characteristic->setValue(encoded, sizeof(encoded));
    Serial.printf("QNH baru: %.2f hPa\n", qnhHpa);
  }
};

class CompassCalibrationCallbacks final : public NimBLECharacteristicCallbacks {
  void onWrite(NimBLECharacteristic *characteristic, NimBLEConnInfo &connInfo) override {
    (void)connInfo;
    const std::string raw = characteristic->getValue();
    if (raw.size() == 1 && static_cast<uint8_t>(raw[0]) == 1) {
      calibrationRequested = true;
    }
  }
};

static void updateSensorsAndNotify() {
  if (!bmpReady || telemetryCharacteristic == nullptr) return;

  const float temperatureC = bmp.readTemperature();
  const float pressurePa = bmp.readPressure();
  if (!isfinite(temperatureC) || !isfinite(pressurePa) || pressurePa <= 0.0f) return;

  const float pressureHpa = pressurePa / 100.0f;
  const float altitudeM = altitudeMeters(pressureHpa, qnhHpa);
  const uint16_t headingCenti = latestMagSampleValid
      ? static_cast<uint16_t>(lroundf(latestHeadingDeg * 100.0f)) % 36000
      : 0xFFFF;

  uint8_t status = 0;
  if (compassCalibrated) status |= 0x01;
  if (calibrationRunning) status |= 0x02;
  if (latestMagSampleValid) status |= 0x04;

  uint8_t packet[13];
  const int16_t temperatureCenti = static_cast<int16_t>(lroundf(temperatureC * 100.0f));
  const uint32_t pressurePaInt = static_cast<uint32_t>(lroundf(pressurePa));
  const int32_t altitudeCm = static_cast<int32_t>(lroundf(altitudeM * 100.0f));

  writeU16Le(packet, static_cast<uint16_t>(temperatureCenti));
  writeU32Le(packet + 2, pressurePaInt);
  writeU16Le(packet + 6, headingCenti);
  writeI32Le(packet + 8, altitudeCm);
  packet[12] = status;

  telemetryCharacteristic->setValue(packet, sizeof(packet));
  telemetryCharacteristic->notify();

  Serial.printf("T=%.2f C | P=%.2f hPa | Alt=%.2f m | Heading=%.2f deg | Kompas=%s calibrated=%u running=%u\n",
                temperatureC, pressureHpa, altitudeM, latestHeadingDeg,
                compassModelName(), compassCalibrated, calibrationRunning);
}

void setup() {
  Serial.begin(115200);
  delay(300);
  Wire.begin(I2C_SDA, I2C_SCL);

  preferences.begin("altimeter", false);
  qnhHpa = preferences.getFloat("qnh", DEFAULT_QNH_HPA);
  if (!isfinite(qnhHpa) || qnhHpa < 800.0f || qnhHpa > 1100.0f) {
    qnhHpa = DEFAULT_QNH_HPA;
    preferences.putFloat("qnh", qnhHpa);
  }
  loadCompassCalibration();

  bmpReady = bmp.begin(0x76) || bmp.begin(0x77);
  if (bmpReady) {
    bmp.setSampling(Adafruit_BMP280::MODE_NORMAL,
                    Adafruit_BMP280::SAMPLING_X2,
                    Adafruit_BMP280::SAMPLING_X16,
                    Adafruit_BMP280::FILTER_X16,
                    Adafruit_BMP280::STANDBY_MS_125);
  } else {
    Serial.println("BMP280 tidak ditemukan pada alamat 0x76 atau 0x77.");
  }

  compassReady = beginCompass();
  if (!compassReady) {
    Serial.println("Kompas tidak ditemukan. Cek QMC5883L di 0x0D atau HMC5883L di 0x1E.");
  }

  NimBLEDevice::init(DEVICE_NAME);
  NimBLEDevice::setMTU(64);
  NimBLEServer *server = NimBLEDevice::createServer();
  server->advertiseOnDisconnect(true);

  NimBLEService *service = server->createService(SERVICE_UUID);
  telemetryCharacteristic = service->createCharacteristic(
      TELEMETRY_UUID, NIMBLE_PROPERTY::READ | NIMBLE_PROPERTY::NOTIFY);
  qnhCharacteristic = service->createCharacteristic(
      QNH_UUID, NIMBLE_PROPERTY::READ | NIMBLE_PROPERTY::WRITE);
  qnhCharacteristic->setCallbacks(new QnhCallbacks());
  compassCalibrationCharacteristic = service->createCharacteristic(
      COMPASS_CAL_UUID, NIMBLE_PROPERTY::WRITE);
  compassCalibrationCharacteristic->setCallbacks(new CompassCalibrationCallbacks());

  uint8_t initialQnh[sizeof(float)];
  writeFloatLe(initialQnh, qnhHpa);
  qnhCharacteristic->setValue(initialQnh, sizeof(initialQnh));
  service->start();

  NimBLEAdvertising *advertising = NimBLEDevice::getAdvertising();
  advertising->addServiceUUID(SERVICE_UUID);
  advertising->setName(DEVICE_NAME);
  advertising->start();
  Serial.printf("BLE siap: %s | QNH %.2f hPa | kompas %s\n",
                DEVICE_NAME, qnhHpa, compassModelName());
}

void loop() {
  if (calibrationRequested && compassReady) {
    calibrationRequested = false;
    startCompassCalibration();
  }

  updateCompass();
  const uint32_t now = millis();
  if (now - lastSampleMs >= 1000) {
    lastSampleMs = now;
    updateSensorsAndNotify();
  }
  delay(5);
}
