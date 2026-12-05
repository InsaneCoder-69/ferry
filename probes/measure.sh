#!/bin/zsh
# Rebuilds the size/RAM probes from ARCHITECTURE.md. Needs only Xcode Command Line Tools.
set -e
cd "$(dirname "$0")"; out=${TMPDIR:-/tmp}/aft-probes; mkdir -p $out
sed 's/(0..<2000)/(0..<50000)/' Probe.swift > $out/Probe50k.swift
swiftc -Osize -parse-as-library -target arm64-apple-macos14 -framework IOUSBHost Probe.swift   -o $out/swiftui
swiftc -Osize -parse-as-library -target arm64-apple-macos14 -framework IOUSBHost $out/Probe50k.swift -o $out/swiftui50k
swiftc -Osize -target arm64-apple-macos14 ProbeKit.swift -o $out/appkit50k
strip -x $out/swiftui $out/swiftui50k $out/appkit50k
ls -l $out/swiftui $out/swiftui50k $out/appkit50k | awk '{print $5" bytes  "$9}'
echo "To measure RAM: run a binary, then: footprint <pid> | grep Footprint"
