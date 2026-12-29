# How much of the Even G2 can Work Bench control?

Stock firmware checked 2026-12-12. Enterprise source reviewed 2026-12-14.

## Direct connection and firmware checks

Work Bench uses its own phone-to-glasses Bluetooth connection. The Even app
can stay closed. If it already owns the link, closing it can make the G2
discoverable again. Neither phone client can reserve the glasses permanently.

The [Enterprise SDK source][native] helped improve discovery, audio handling
and version checks. [Attribution and changes](../third_party/even_devices/README.md)
list the adapted routines. Work Bench uses its existing Bluetooth client,
without the Enterprise runtime. Even's [licensed connection flow][connect]
requires a [device and app license][licenses]. That separate flow does not
grant control of firmware startup, the native Menu or another app's connection.

After connecting, check **Tools → Diagnostics**. The G2 reports both versions
in its normal settings reply. Work Bench accepts a matching reply from this
session with a valid checksum and two numeric versions. It reports each side
separately when they differ. These values describe the installed firmware.
They do not say which update Even currently offers.

### Inspect a firmware file offline

Run the following on the computer with a complete G2 EVENOTA file from Even.
The two optional version arguments are the current left and right versions.

```sh
dart run tool/check_g2_firmware.dart '<package.evenota>' 2.5.0.14 2.5.0.14
```

The tool checks the G2 model tag, table boundaries, component headers and
checksums, and prints a SHA-256 digest. Compare it with a trusted release
digest if one is available. A checksum cannot prove publisher identity or
device compatibility. The tool makes no Bluetooth connection and never flashes
firmware. Even's [official update API][ota] requires the complete package and
target version, then checks both lenses again after reconnecting.

## Stock firmware check

Both temples reported **2.2.6.10** before the update and **2.5.0.14** afterward
through the Bluetooth Device Information firmware revision characteristic.
Even App 2.5.0 offered no newer update for this pair. Work Bench reconnected
and received microphone audio. No community firmware was installed.

Under **Dashboard → HeadUp display**, turning off **HeadUp Dashboard** persisted
after restarting Even App and reconnecting the G2. Physical head movement was
not tested. The [Menu gesture][menu] is tap then hold. The long-press
[shortcut picker][shortcut] listed native features and installed Even Hub
plug-ins. It offered no way to pin the standalone Work Bench Android client
or launch it automatically on boot.

## Custom firmware options

**For a custom Work Bench interface, the closest public option is the
g2flash patch set used by Faceclaw.** It lets a cooperating phone app draw
on the full display and intercept the Menu gesture while it controls the screen.
None of the reviewed projects demonstrates a complete G2 operating system
rebuilt from source and running independently of the vendor firmware.
For hold-to-talk, test stock firmware first.

## Which approach fits the goal?

| Goal | Available approach | Remaining limit |
| --- | --- | --- |
| Use real R1 or temple hold and release in a Hub page | [Even Hub Device APIs][input] document both events. | Work Bench connects directly over Bluetooth. Its event stream still needs verification on the installed firmware. |
| Build a supported Flutter companion | The [Enterprise SDK][enterprise] supports direct device connections, [pages, gestures, microphone and motion][pages]. | Requires G2 firmware 2.5.0+ and a device license. Even offers three free development licenses. Its [update API][ota] only documents G2 release packages. |
| Replace the visible interface, including Menu handling | [Faceclaw][faceclaw] uses g2flash patches. The [Glassly fork][glassly] offers a separate firmware and client combination. | Both depend on a compatible phone client. Suppressing one Menu path during a session does not guarantee control after reboot, disconnect or loss of the display session. |
| Rebuild the firmware itself | [openCFW][reconstruction] is reconstructing the G2 and R1. | Its G2 reference is 2.2.6.10. The project still uses original binary regions in hybrid builds. A complete source rebuild remains unfinished. |

The [openCFW hardware research][reconstruction] identifies an Apollo510B
processor in each temple, with separate components for Bluetooth, voice and
touch. The R1 has its own processor and firmware. Drawing a full screen
does not grant control over those components or the boot process.

Even explicitly invites [partner requests for custom firmware behavior][input].
For a supported kiosk, ask about automatic launch on boot, Menu ownership,
behavior when the phone disconnects and recovery after a failed update.

## What the community patches change

The [g2flash project linked by Faceclaw][faceclaw] documents a 640×480 drawing
surface beyond the standard 576×288 Hub area, on-device drawing commands,
source-specific holds, wake-word routing and wear detection. The phone can
take temporary control of the display. During that time the patch can deliver
tap-then-hold as private event `11` and suppress the usual Menu action.
Installing the patch alone would leave Work Bench using its existing Hub pages.
The [Faceclaw preview][preview] is a way to evaluate the interface without
changing the glasses.

**Check the starting version before choosing a path.** Faceclaw 0.9.1 uses
patches based on stock **2.3.0.24** and lists **2.4.1.4** as its highest
validated starting version. The **2.5.0+** required by Even's Enterprise SDK
falls outside that range. A newer version is unverified by that release.
Do not assume an upgrade or a downgrade is safe. The patch family and
revision also matter because both families can report their stock base version.

Faceclaw offers a return to stock while the device can still accept updates.
A crash before Bluetooth starts can prevent that. The [community recovery
project][recovery] also limits its stock-case reinstall path to responsive
temples. Reserve firmware experiments for a spare pair. Even's [warranty
policy][warranty] excludes damage caused by unauthorized software.

## What to verify in Work Bench first

The [July hardware test](G2_R1_HUB_LONG_PRESS.md) found a plain hold opened
Menu in Hub and only Terminal reported both press and release. Even now
documents [tap followed by hold for Menu][menu] on firmware 2.2.9+ and
[plain hold and release][input] on the G2 and R1 with Hub SDK 0.0.14+ and
Even App 2.2.9+. Even still owns the [contextual menu][context]. A shortcut
to [launch an installed plug-in][shortcut] is a separate feature.

In a local check, [`decodeG2Gesture`](../lib/src/protocol/g2_protocol.dart)
preserved the type and R1 source (`2`) of each synthetic Hub system event.
These results describe the decoder only.

| Event type | Documented meaning | Work Bench label |
| --- | --- | --- |
| 0 | Tap | `single_tap` |
| 5 | Foreground exit | `foreground_exit` |
| 9 | Hold starts | `unknown_9` |
| 10 | Hold released | `unknown_10` |
| 11 | Tap then hold on compatible patched firmware | `unknown_11` |

1. Record the firmware versions of both temples and the ring, without serial
   numbers. With Work Bench as the only phone client, compare plain hold and
   release against tap-then-hold on the ring and each temple. Check for ordered
   pairs of 9 and 10, their sources when provided, and whether the page survives.
2. Check Menu dismissal separately. Even documents a contextual overlay that
   emits 4 on open and 5 on dismissal while the underlying page stays active.
   [Work Bench recovery](../lib/src/ble/g2_connection.dart) currently marks the
   page absent on 5 and can infer a hold. Confirm the actual sequence before
   changing recovery. A page exit alone cannot establish when a finger lifted.
3. If full-screen control is essential, evaluate a separate display and input
   adapter for one known patch revision on both temples. Keep the existing Hub
   path for stock devices. Verify disconnect, restart, normal wearer exit and
   return to stock. Preserve continuous LC3 capture and validate audio separately
   with the [repository's physical test procedure][audio].

## Source revisions

The [Faceclaw project site][faceclaw] links its source and upstream firmware
patches. The version comparison uses Faceclaw `0.9.1`,
`app/g2/firmware-compat.ts`. The behavior and recovery checks use the README
files at g2flash `f6fdd42389`, Glassly g2flash `ed131d1db1`,
evenRealities-openCFW `ccef3c7a46` and evenRealities-webflasher `946d619ddd`.

[input]: https://hub.evenrealities.com/docs/build/device-apis
[menu]: https://support.evenrealities.com/hc/en-us/articles/14269160297999-Menu
[context]: https://hub.evenrealities.com/docs/build/contextual-menu
[shortcut]: https://support.evenrealities.com/hc/en-us/articles/17948162341391-Gesture-Customization
[enterprise]: https://hub.evenrealities.com/docs/enterprise
[native]: https://github.com/even-realities/enterprise_sdk/tree/0.1.0-beta.17
[licenses]: https://hub.evenrealities.com/docs/enterprise/licenses
[connect]: https://hub.evenrealities.com/docs/enterprise/connect
[pages]: https://hub.evenrealities.com/docs/enterprise/evenhub
[ota]: https://hub.evenrealities.com/docs/enterprise/ota
[faceclaw]: https://faceclaw.org/
[preview]: https://faceclaw.org/install.html
[glassly]: https://docs.glasslyos.com/bluetooth-sdk/hardware/
[reconstruction]: https://mixed-news.com/en/opencfw-even-g2-r1-ring-decompilation-byte-identical-rebuild/
[recovery]: https://mixed-news.com/en/even-realities-webflasher-official-g2-r1-firmware-no-custom-builds/
[warranty]: https://support.evenrealities.com/hc/en-us/articles/13558587234575-Warranty-Policy
[audio]: ../.agents/skills/kokoro-g2-transcription-loop/SKILL.md
