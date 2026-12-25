![HK-LanBeam: encrypted file transfer between Android, Mac, Windows and iPhone](assets/graphics/banner.png)

# HK-LanBeam

Send movies, photos, files and text between your own devices on the same local
network. Encrypted, with no server, no account and no internet needed after
installation.

## Download

| Device | Package | Status |
| --- | --- | --- |
| Android 10 or newer | [HK-LanBeam-1.0.1-25-12-2026-Android.apk](https://github.com/HumayunNaveedKhan/HK-lanbeam/raw/main/packages/android/HK-LanBeam-1.0.1-25-12-2026-Android.apk) | Confirmed on real devices, to Android and to Mac (test build of the same day) |
| Mac, Intel or Apple silicon, macOS 12 or newer | [HK-LanBeam-1.0.1-25-12-2026-macOS.pkg](https://github.com/HumayunNaveedKhan/HK-lanbeam/raw/main/packages/macos/HK-LanBeam-1.0.1-25-12-2026-macOS.pkg) | Confirmed with Android on a MacBook Pro 2020 (test build of the same day) |
| Windows 10 or 11, 64-bit | [HK-LanBeam-1.0.1-25-12-2026-Windows-setup.exe](https://github.com/HumayunNaveedKhan/HK-lanbeam/raw/main/packages/windows/HK-LanBeam-1.0.1-25-12-2026-Windows-setup.exe) | Automated tests pass on Windows; not yet tried with other devices |
| Windows, without installing | [HK-LanBeam-1.0.1-25-12-2026-Windows-portable.zip](https://github.com/HumayunNaveedKhan/HK-lanbeam/raw/main/packages/windows/HK-LanBeam-1.0.1-25-12-2026-Windows-portable.zip) | As above |
| iPhone, iOS 15 or newer | [HK-LanBeam-1.0.1-25-12-2026-iPhone-unsigned.ipa](https://github.com/HumayunNaveedKhan/HK-lanbeam/raw/main/packages/iphone/HK-LanBeam-1.0.1-25-12-2026-iPhone-unsigned.ipa) | Compiles; not yet run on an iPhone. Must be signed, see below |

Checksums: [packages/SHA256SUMS.txt](packages/SHA256SUMS.txt).

The packages are not signed by Apple or Microsoft, so each system shows a warning
the first time. The steps below cover it. Only continue with files downloaded
from this repository.

## Install

### Android

1. Uninstall any earlier LANBeam test version. It was signed with a different
   key, so this one cannot install over it.
2. Download the APK on the phone and open it.
3. If asked, allow your browser or file manager to install unknown apps.
4. Tap Install, then Open.

### Mac

1. Download the `.pkg` and double-click it. macOS says it cannot be verified:
   click Done.
2. Open System Settings > Privacy & Security, scroll down, and click Open Anyway
   next to the HK-LanBeam message.
3. Follow the installer, then open HK-LanBeam from Applications.
4. Choose Allow when asked about the local network.

Coming from the earlier test version: delete `LANBeam` from Applications. Your
paired devices are kept.

### Windows

1. Download the setup file and run it. If the browser says it is not commonly
   downloaded, choose Keep.
2. If "Windows protected your PC" appears, click More info > Run anyway.
3. Follow the installer. It adds a firewall rule that lets HK-LanBeam accept
   connections on private and domain networks, and removes it on uninstall.
4. Your Wi-Fi must be set to Private: Settings > Network & internet > Wi-Fi >
   your network > Private network.

Portable version: unzip it, run `lanbeam.exe`, and tick Private networks when
Windows Firewall asks.

### iPhone

Apple only allows signed apps, so the file must be signed with an Apple ID. From
a Mac or Windows PC, with [Sideloadly](https://sideloadly.io/):

1. Connect the iPhone by cable and drag the `.ipa` into Sideloadly.
2. Enter an Apple ID and click Start. Sideloadly is not made by Apple, so use a
   spare Apple ID.
3. On the iPhone, trust the Apple ID in Settings > General > VPN & Device
   Management, and turn on Settings > Privacy & Security > Developer Mode.
4. Open HK-LanBeam and choose Allow when asked about the local network.

With a free Apple ID the app stops opening after 7 days and must be installed
again. A paid Apple Developer account extends that to a year.

## Use

| 1. Pair | 2. Accept | 3. Done |
| --- | --- | --- |
| ![Pairing dialog with a six-digit code](assets/graphics/screen-pair.png) | ![Dialog asking to accept a 1 GB video](assets/graphics/screen-offer.png) | ![Finished transfer at 70.4 MB/s](assets/graphics/screen-done.png) |

1. Open HK-LanBeam on both devices, on the same Wi-Fi.
2. Tap Pair, check that both screens show the same 6 digits, and confirm on both.
   Once per pair of devices.
3. Tick one or more devices, then choose Files, Photos or Text. On a computer you
   can also drop files on the window.

Received files are in `Download/LANBeam` on Android, `Downloads/LANBeam` on Mac
and Windows, and Files > On My iPhone > HK-LanBeam on the iPhone.

### If the devices do not see each other

- Check that both are on the same Wi-Fi, not a guest network.
- Windows: set the network to Private (see above).
- Mac: System Settings > Privacy & Security > Local Network > HK-LanBeam on.
- Use Pair by address with the address shown at the top of the other screen.

## Getting full speed

- Two devices on one access point share the air: each byte is transmitted twice,
  so expect about half of what one device gets alone. Putting the Mac on
  Ethernet to the router removes one of the two hops and is the biggest gain.
- Use 5 GHz with an 80 MHz channel, not 2.4 GHz, and stay near the router.
- No router: connect the other devices to a phone's hotspot. That is a single
  hop, and no mobile data is used by the transfer.
- Guest networks and "AP isolation" block devices from seeing each other.

## Security design

| Threat | Defence |
| --- | --- |
| Eavesdropping | Control link: TLS 1.3. File data: AES-256-GCM (BoringSSL), new random key per transfer, separate derived key per connection |
| Man in the middle while pairing | 6-digit code covers both certificates, with a commitment so it cannot be searched for: 1 in 1,000,000 per attempt |
| Man in the middle later | Certificate pinned by SHA-256; any other certificate is refused |
| Strangers on the Wi-Fi | Paired devices only (HMAC challenge-response with a 256-bit shared key) |
| Tampering | Every 2 MiB chunk is authenticated before it is written |
| Malicious file names | Reduced to a plain name inside the `LANBeam` folder; never overwrites |

Limits, so you can judge them:

- This is new code with its own data framing on top of standard primitives. It
  has automated tests but no independent security audit.
- Device name, app identity and address are visible to others on the network,
  and the amount of data transferred can be observed.
- Keys are in the app's private storage, not in the Keychain or Android
  Keystore. Someone with root or your unlocked Mac account can read them.
- Discovery covers the local /24 (254 addresses). On larger networks use Pair by
  address.

## Not supported

Sending folders, transfers while the app is in the background (iOS suspends it;
the transfer resumes on return if you are back soon), Android 9 and older,
IPv6-only networks.

## Developing

Flutter 3.50.4. `lib/core` has no Flutter imports: `node.dart` is pairing,
transfers and resume, `workers.dart` the parallel encrypted streams, `wire.dart`
the TLS link, `discovery.dart` finding devices, `storage.dart` file access.

```bash
flutter test
```

Windows, Mac and iPhone packages are built and tested by
[.github/workflows/build.yml](.github/workflows/build.yml). The Android signing
key is not in this repository.

## Licence

Open source under the [MIT License](LICENSE). Copyright © 2026-27 HS Solutions.

You may use, change, share and sell it, provided the copyright and licence notice
stays with it. It comes without warranty. The 1.0.0 packages still show older,
stricter terms; the MIT License applies to them as well.

Open-source components keep their own licences, listed in the app under
About > View licenses.
