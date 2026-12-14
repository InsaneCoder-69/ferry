#!/bin/bash
# Builds the Linux overlay package from the Ferry checkout: real LinkCore sources + real harness test files,
# with Apple-only pieces swapped for stand-ins (shims/). Run after any change in the repo.
set -euo pipefail
. "$(dirname "$0")/bench/env.sh"; R=$REPO; P=$PKG
rm -rf $P; mkdir -p $P/Sources/{LinkCore,LinkHarness,CryptoKit,Network}
cp $LB/shims/CryptoKit/*.swift $P/Sources/CryptoKit/
cp $LB/shims/Network/*.swift $P/Sources/Network/
cp $LB/shims/LinkCoreLinux/*.swift $P/Sources/LinkCore/
for f in $R/Sources/LinkCore/*.swift; do
  b=$(basename $f)
  case $b in
    VideoNal.swift) ;;   # VideoToolbox/CoreMedia (Phone Screen decode): Mac only
    DirectPath.swift)   # BSD sockets: same code, Linux spellings (no sin_len, Glibc)
      sed -e 's/^import Darwin/import Glibc/' -e 's/Darwin\.close/Glibc.close/g' \
          -e 's/[a-z0-9]*\.sin6*_len = UInt8(MemoryLayout<sockaddr_in6*>\.size); //g' \
          -e 's/SOCK_DGRAM/Int32(SOCK_DGRAM.rawValue)/g' -e 's/IPPROTO_UDP/Int32(IPPROTO_UDP)/g' -e 's/IPPROTO_IPV6,/Int32(IPPROTO_IPV6),/g' \
          -e '/SO_NOSIGPIPE/d' -e 's/flags & \(IFF_[A-Z]*\)/flags \& Int32(\1)/g' \
          -e 's/Int(sa\.pointee\.sa_len)/(Int32(sa.pointee.sa_family) == AF_INET6 ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size)/' $f > $P/Sources/LinkCore/$b ;;
    RelayTransport.swift)   # URLSession lives in FoundationNetworking on Linux
      { echo "#if canImport(FoundationNetworking)"; echo "import FoundationNetworking"; echo "#endif"; cat $f; } > $P/Sources/LinkCore/$b ;;
    *) ln -s $f $P/Sources/LinkCore/$b ;;
  esac
done
H=$R/Sources/ferry-harness
for f in $H/*.swift; do
  b=$(basename $f)
  case $b in main.swift|FarGuardTests.swift|VideoNalTests.swift) ;; *) ln -s $f $P/Sources/LinkHarness/$b ;; esac
done
mkdir -p $P/Sources/BleSim; cp $LB/shims/BleSim/*.swift $P/Sources/BleSim/
mkdir -p $P/Sources/MacSim; cp $LB/shims/MacSim/*.swift $P/Sources/MacSim/
{ echo "import Foundation"; echo "import LinkCore"; sed -n '/^\/\/\/ The link session.s byte pipe over the USB cable/,$p' $R/Sources/FerryLink/UsbAoa.swift; } > $P/Sources/MacSim/UsbTransport.swift
# main.swift: drop the simulated-MTP-phone parts (MTPKit/FerryCore/FakePhone, Mac only), keep the rest as is.
M=$P/Sources/LinkHarness/main.swift
{ echo "import Foundation"; echo "import LinkCore"; echo "import Network"; echo "import CryptoKit"; echo "#if canImport(Glibc)"; echo "import Glibc"; echo "#endif"
  sed -n '/^setvbuf/,/^\/\/\/ A controller with a ready simulated phone/p' $H/main.swift | sed '$d'
  sed -n '/^test("Mac beacon token/,$p' $H/main.swift | grep -v '^farGuardTests()\|^videoNalTests()'
} > $M
# swift-crypto from GitHub, or a local checkout named by LINKBENCH_SWIFT_CRYPTO (offline machines).
if [ -n "${LINKBENCH_SWIFT_CRYPTO:-}" ]; then DEP=".package(path: \"$LINKBENCH_SWIFT_CRYPTO\")"
else DEP='.package(url: "https://github.com/apple/swift-crypto.git", exact: "3.12.3")'; fi
cat > $P/Package.swift <<PKG
// swift-tools-version:6.0
import PackageDescription
let package = Package(
    name: "FerryLinux",
    dependencies: [$DEP],
    targets: [
        .target(name: "CryptoKit", dependencies: [.product(name: "Crypto", package: "swift-crypto")]),
        .target(name: "Network", dependencies: [.product(name: "Crypto", package: "swift-crypto")]),
        .target(name: "LinkCore", dependencies: ["CryptoKit", "Network"]),
        .executableTarget(name: "MacSim", dependencies: ["LinkCore", "CryptoKit"]),
        .executableTarget(name: "BleSim", dependencies: ["LinkCore"]),
        .executableTarget(name: "LinkHarness", dependencies: ["LinkCore", "CryptoKit", "Network"]),
    ],
    swiftLanguageModes: [.v5]
)
PKG
echo "overlay ready: $(ls $P/Sources/LinkCore | wc -l) LinkCore files, $(ls $P/Sources/LinkHarness | wc -l) harness files"
