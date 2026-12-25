# LANBeam

Encrypted file transfer between Android, iPhone and Mac on the same local
network. No server, no account, no internet needed after installation.

## Install

### Android (10 or newer)

Copy `LANBeam.apk` to the phone, open it, and allow installs from that source.
The APK is signed with a throwaway debug key, so an APK you build yourself later
will not install over it: uninstall first, then pair again.

### Mac (Intel) and iPhone

These two must be built on the Mac, because Apple's tools only run there.

1. Install Xcode from the App Store and open it once. It must be new enough for
   the iOS version on the iPhone.
2. Install Flutter 3.50.4, **macOS x64** build, from
   https://docs.flutter.dev/install/archive and add its `bin` folder to `PATH`.
3. Check the tools: `flutter doctor`. The Xcode line must be green. If it asks
   for CocoaPods, install that too.

Mac app:

```bash
cd lanbeam
flutter pub get
flutter build macos --release
cp -R build/macos/Build/Products/Release/lanbeam.app /Applications/LANBeam.app
```

If macOS asks about incoming connections or the local network, choose Allow.

iPhone:

```bash
open ios/Runner.xcworkspace
```

In Xcode: Runner target > Signing & Capabilities > pick your Apple ID as Team,
and change the bundle identifier if Xcode says it is taken. On the iPhone turn on
Settings > Privacy & Security > Developer Mode. Connect the cable, then:

```bash
flutter run --release
```

Trust the certificate under Settings > General > VPN & Device Management, and
choose Allow when the app asks about the local network. Use `--release`: debug
builds are far slower.

With a free Apple ID the iPhone app stops opening after 7 days and must be
installed again. A paid Apple Developer account extends that to a year.

## Use

1. Open LANBeam on both devices, on the same Wi-Fi.
2. Tap Pair, check that both screens show the same 6 digits, confirm on both.
   Once per pair of devices.
3. Tick one or more devices, then Files, Photos or Text. On the Mac you can also
   drop files on the window.

Received files: `Download/LANBeam` on Android, `Downloads/LANBeam` on the Mac,
Files > On My iPhone > LANBeam on the iPhone (with an Add to Photos button).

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
| Malicious file names | Reduced to a plain name inside the LANBeam folder; never overwrites |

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

```bash
flutter test
```

```bash
dart run tool/bench.dart 1000
```

`lib/core` has no Flutter imports: `node.dart` is pairing, transfers and resume,
`workers.dart` the parallel encrypted streams, `wire.dart` the TLS link,
`discovery.dart` finding devices, `storage.dart` file access.
