#!/bin/bash
# make_pkg.sh <HK-LanBeam.app> <output.pkg>
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
mkdir "$work/root" "$work/res"
ditto "$1" "$work/root/HK-LanBeam.app"
cp "$here/../../LICENSE" "$work/res/LICENSE.txt"
pkgbuild --analyze --root "$work/root" "$work/c.plist"
# Otherwise the installer updates any copy of the app it finds elsewhere on disk
# instead of installing into /Applications.
/usr/libexec/PlistBuddy -c "Set :0:BundleIsRelocatable false" "$work/c.plist"
pkgbuild --root "$work/root" --component-plist "$work/c.plist" \
  --identifier pk.lanbeam.lanbeam --version 1.0.0 \
  --install-location /Applications "$work/app.pkg"
productbuild --distribution "$here/distribution.xml" --package-path "$work" \
  --resources "$work/res" "$2"
rm -rf "$work"
