# Even Devices source attribution

Work Bench adapts selected routines from the
[Even Devices Android SDK, tag 0.1.0-beta.17](https://github.com/even-realities/enterprise_sdk/tree/0.1.0-beta.17).
The Dart changes use the existing Work Bench BLE client and decoder. No SDK
binary, license bundle, authentication code or firmware image is included.

- `G2EvenHubCoordinator.kt` supplies the LC3 packet layouts. Work Bench also
  handles the existing two-byte envelope and selects a single active source.
- `G2OtaVersionWire.kt` supplies the BASIC_SETTING reply fields and version
  comparison rules. Work Bench checks the existing status request.
- `G2OtaWire.kt` supplies the EVENOTA component checks and CRC algorithm for
  the offline package inspector. No transfer code is included.

See [NOTICE](NOTICE) and the [Apache 2.0 license](LICENSE). The scan response
handling follows the address-based identity updates in `BleScanPipeline.kt`
from [flutter_ezw_ble](flutter_ezw_ble_LICENSE), with an independent Dart
implementation for Work Bench's device model.
