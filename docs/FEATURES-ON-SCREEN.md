# Every feature, and where a person reaches it (owner's rule: all of it on both main screens)

| Feature | Mac (Ferry window) | Phone (Ferry app) |
|---|---|---|
| See and control the phone screen | Phone Screen tile | This screen tile |
| Notifications with reply | automatic (listed under Automatic) | automatic (listed) |
| Clipboard both ways | Clipboard tile + automatic | Clipboard tile + automatic |
| Send files | Files tile | Files tile |
| Browse phone files | Phone Files tile | Phone files tile (opens on the Mac) |
| Webcam | Camera tile | Webcam tile (opens on the Mac) |
| Messages (read, send) | Messages tile | Messages tile (opens on the Mac) |
| Recent photos | Photos tile | Photos tile (opens on the Mac) |
| Calls: see, answer, dial | Contacts tile (Call; or type a number) + incoming automatic | Contacts tile (opens on the Mac) |
| Ring / find the phone | Ring tile | listed |
| Hotspot (one click, nothing typed) | Hotspot tile (click again to leave) | Hotspot tile |
| Wired internet | Wired Internet tile | Wired internet tile |
| Quick Share | Quick Share tile + Receive switch | Quick Share tile |
| Handoff (phone's open page) | Phone's Page tile | automatic |
| Universal Control | switch "Use the phone past the right edge" | automatic once the one switch is on |
| Lock the Mac when the phone leaves | switch | listed |
| Do Not Disturb sync | switch | automatic |
| Battery and status | status line | — |
| Pair | Pair a Phone tile | Pair a Mac tile |
| Share this Mac's Wi-Fi (needs the Mac's admin password) | menu only (owner's trust rule) | — |
| Control over Wi-Fi with adb (developers) | menu only | — |
| Contacts (live, nothing kept): search, Call, Text | Contacts tile | Contacts tile (opens on the Mac) |

Permissions (owner's decision, 2026-12-09): the phone asks for one switch, Accessibility → "Ferry: use from Mac"; with it Ferry
answers its own prompts. Notification access is Android's own separate switch. The Mac asks Local Network and Notifications at
first launch; Bluetooth, Location and Accessibility only when the feature that needs them is first used. macOS lets no app
grant itself permissions (System Integrity Protection), so that is the floor.
