# scrcpy (vendored server)

This folder vendors the scrcpy device-side server, unmodified, for Ferry's opt-in wireless control.

| Field | Value |
|---|---|
| Component | scrcpy server (`scrcpy-server-v5.0.1`, run on the phone by Ferry through `app_process`) |
| Upstream | https://github.com/Genymobile/scrcpy |
| Version | 5.0.1 (latest release when fetched, 2026-12-06) |
| Release asset | https://github.com/Genymobile/scrcpy/releases/download/v5.0.1/scrcpy-server-v5.0.1 |
| Source tree | https://github.com/Genymobile/scrcpy/tree/v5.0.1 |
| SHA-256 | `764eb6f79811d5211fe9df341120882ba9994c7a61b897d7bf3fb662e53bc536` (matches the release's SHA256SUMS.txt) |
| Size | 733930 bytes |
| License | Apache License 2.0 (copy in `LICENSE` next to this file) |
| Modifications | None. The jar is the upstream release asset, byte for byte. |

The wire format Ferry uses (control messages, device name handshake, server options) was taken from the v5.0.1 sources:
`app/src/control_msg.c`, `server/.../control/ControlMessageReader.java`, `server/.../Options.java`, `server/.../device/DesktopConnection.java`.

## Attribution

scrcpy is distributed under the Apache License, Version 2.0 (full text in `LICENSE` next to this file, copied unchanged from the v5.0.1 tag). The upstream LICENSE file carries no separate copyright line; the work is by the scrcpy contributors at https://github.com/Genymobile/scrcpy.

The server must match the client version exactly: Ferry passes `5.0.1` as the first argument.
