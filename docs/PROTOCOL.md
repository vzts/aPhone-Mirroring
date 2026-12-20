# Wire protocols

This describes the protocols implemented by this checkout. The bundled server
is scrcpy 5.0.1 with patches for [touch timing](../Helpers/TimedTouch/controller.patch),
[wireless transport](../Helpers/WirelessVideo/server.patch)
and the [phone cursor](../Helpers/PhoneCursor/server.patch).
The release, revision and hashes are in [versions.env](../scripts/versions.env).
Use [StreamTests](../Packages/ScrcpyClient/Tests/ScrcpyClientTests/StreamTests.swift)
and [MirrorLifecycleTests](../Tests/MirrorLifecycleTests.swift) as byte-level examples.

## 1. ADB host service

[ADBConnection](../Packages/ADBKit/Sources/ADBKit/ADBConnection.swift) connects
to the local adb server on port 5037 by default. A request starts with four
ASCII hex digits giving the UTF-8 byte count. The server replies with `OKAY`
or `FAIL`. A failure carries another four hex digits and a UTF-8 explanation.

| Request | Successful response |
|---|---|
| `host:version` | Length-prefixed four-digit hex version |
| `host:devices-l` | Length-prefixed device list |
| `host:track-devices-l` | Repeated length-prefixed lists as device state changes |
| `host:transport:<serial>` | The next request goes to that transport |
| `host-serial:<serial>:forward:tcp:<port>;localabstract:<name>` | Second status reporting the bind |

After transport selection, `shell:<command>` streams combined output to EOF.
This legacy service has no exit code. Filesystem operations check an explicit
success response. `sync:` switches to the binary protocol below. Both
`reverse:forward:localabstract:<name>;tcp:<port>` and
`reverse:killforward:localabstract:<name>` require a second status.

## 2. ADB sync

All numeric fields are unsigned 32-bit little-endian values. A string or byte
block starts with its length. Each message begins with a four-byte ASCII ID.

| ID | Direction | Fields after ID |
|---|---|---|
| `STAT` | Mac → phone | Path |
| `STAT` | Phone → Mac | Mode, size, modification time |
| `LIST` | Mac → phone | Directory path |
| `DENT` | Phone → Mac | Mode, size, modification time, name |
| `DONE` after LIST | Phone → Mac | 16 bytes of padding |
| `RECV` | Mac → phone | Path |
| `SEND` | Mac → phone | One string containing `path,decimalMode` |
| `DATA` | Either | Byte block |
| `DONE` after RECV | Phone → Mac | Four bytes of padding |
| `DONE` after SEND | Mac → phone | Modification time in Unix seconds |
| `OKAY` after SEND | Phone → Mac | Four bytes of padding |
| `FAIL` | Phone → Mac | Error string |
| `QUIT` | Mac → phone | Four zero bytes |

[SyncSession](../Packages/ADBKit/Sources/ADBKit/SyncProtocol.swift) buffers
incoming data across record boundaries. It sends up to 64 KiB per DATA frame
and accepts up to 1 MiB. The timeout measures inactivity. A cancelled batch
closes the connection without appending QUIT to a partial frame. Legacy size
fields hold only the low 32 bits, so progress estimates can be inaccurate for
files of 4 GiB or more.

## 3. scrcpy launch and teardown

[ScrcpyServerLauncher](../Packages/ScrcpyClient/Sources/ScrcpyClient/ScrcpyServerLauncher.swift)
uses a random eight-digit hexadecimal session ID with the high bit clear.
The Java server parses it as a signed integer.

1. Upload `scrcpy-server.jar` through sync SEND to
   `/data/local/tmp/scrcpy-server-<scid>.jar` with mode `0444`.
2. Wait for a loopback-only `NWListener` to bind an available port.
3. Install the reverse tunnel for `localabstract:scrcpy_<scid>`.
4. Run `app_process / com.genymobile.scrcpy.Server 5.0.1` through the selected
   shell with the uploaded jar in `CLASSPATH`. Keep the shell open and drain its
   output. A new desktop reports its own ID in `New display: WxH/DPI (id=N)`.
5. Accept video, optional audio and optional control in that order. With audio
   disabled the second connection is control. Launch waits for the first
   video session packet, then accepts any extra wireless sockets on the same
   reverse mapping before handing the sockets to the caller.
6. On stop, close the streams, listener and shell and remove this session's
   reverse mapping. The server unlinks its jar during normal startup. The
   launcher removes it if startup fails.

## 4. Video

All scrcpy multi-byte fields below are big-endian. In reverse-tunnel mode the
first video session starts with **80 bytes**. There is no dummy byte.

| Offset | Size | Value |
|---|---|---|
| 0 | 64 | UTF-8 device name padded with NULs |
| 64 | 4 | ASCII `h264` or `h265`, checked against the request |
| 68 | 4 | Session flags with the high bit set |
| 72 | 4 | Width |
| 76 | 4 | Height |

The first 68 bytes appear only once. A 12-byte session packet can appear
again after a resize or rotation. A high bit set in the first byte identifies
that packet. Its final eight bytes are dimensions. No media payload follows.

The default video target is 4 Mbps at up to 60 fps at native resolution.
On Wi-Fi at 30 fps or above (or uncapped), the client requests
`video_lanes=4 adaptive_video=true`. The bundled server requests constant
bitrate when supported. USB and low-data mode omit both options.

* An ordinary session header selects a single video socket. The server also
  uses this format if it cannot open the extra sockets during setup.
* Fixed multi-socket sessions use `0x80415000 | (count << 1) | clientResize`.
* Adaptive sessions use `0x80415100 | (4 << 1) | clientResize`. The server
  starts with three active video sockets. Only in this mode, the top two
  bits of each video payload length hold the active count minus one.
  The remaining 30 bits encode the byte length.

For a physical display with control, the client also requests `phone_cursor=true`.
The server sets bit 24 (`0x01000000`) on a recognized session marker to
advertise cursor support. A single socket then uses `0x81415002` plus the
resize bit. The client clears bit 24 before checking the lane marker.
A stock session, a virtual desktop or a server without this capability
never receives a cursor hint.

The encoder sends complete packets starting on socket zero. After each
packet, including codec configuration, both ends advance to
`(index + 1) % activeCount` using the count on that packet. A session header
shares the next packet's socket and never advances or resets the cursor.
The client can request 2, 3 or 4 active sockets with one byte sent back on
the primary video socket. The server checks for feedback every eight packets.
The client follows the advertised count even while a request is in flight.

Control uses an independent fixed rotation through the original control socket
and **all** extra sockets, regardless of the active video count. Device messages
stay on the original control socket. All sockets share one ADB reverse mapping.
A socket failure after negotiation ends the session to preserve packet order.

For a normal frame, [StreamFraming](../Packages/ScrcpyClient/Sources/ScrcpyClient/StreamFraming.swift)
reads an eight-byte timestamp and flags, a four-byte payload length, then
exactly that many bytes. Bit 63 is clear, bit 62 marks codec configuration,
bit 61 marks a keyframe and bits 0–60 contain the PTS in microseconds.
Video payloads are limited to 64 MiB. The decoder converts Annex B NAL units
to length-prefixed samples for VideoToolbox.

## 5. Audio

The audio socket starts with a four-byte codec ID. The bundled server sends
`opus`, `flac`, `00 61 61 63` (AAC) or `00 72 61 77` (raw PCM). The reader also
accepts legacy space padding for AAC and raw PCM. The normal frame header is
the same as video. A session flag on an audio frame is invalid. Audio payloads
are limited to 1 MiB.

## 6. Control messages

Each [ControlMessage](../Packages/ScrcpyClient/Sources/ScrcpyClient/ControlMessage.swift)
starts with one type byte. Strings use byte counts and UTF-8. Position is
`x:i32 y:i32 width:u16 height:u16` in video coordinates.

| Type | Operation | Payload used by this client |
|---|---|---|
| 0 | Keycode | Action u8, keycode i32, repeat u32, meta state u32 |
| 1 | Text | Length u32, up to 300 bytes |
| 2 | Touch | Action u8, pointer ID u64, position, pressure u16, action button u32, buttons u32 |
| 3 | Scroll | Position, horizontal i16, vertical i16, buttons u32 |
| 4 | Back or screen on | Action u8 |
| 5, 6, 7 | Expand notifications, expand settings, collapse panels | Empty |
| 8 | Get clipboard | Copy key u8 |
| 9 | Set clipboard | Sequence u64, paste u8, length u32, up to 262130 bytes |
| 10 | Display power | One byte, zero for off |
| 11 | Rotate | Empty |
| 12 | Create UHID | ID, vendor and product u16, name length u8 and name, descriptor length u16 and descriptor |
| 13 | UHID input | ID u16, length u16 and report |
| 14 | Destroy UHID | ID u16 |
| 15 | Open hard keyboard settings | Empty |
| 16 | Start app | Name length u8 and package |
| 17 | Reset video | Empty |
| 21 | Resize display | Width and height u16 |
| 22 | Scan file | Path length u32 and path |
| 112 | Phone cursor | Mode u8, start x/y and end x/y u16, duration in ms u16 |

Cursor coordinates are fractions of the video bounds from the top left,
scaled to 0–65535. Modes 0, 1, 2 and 3 hide, follow input, show an external
gesture or follow with a press. Bit 7 requests reduced motion. The cursor
worker draws on the physical display without injecting input. During normal
movement it reads the coordinates already in touch and scroll messages.
The worker hides the layer on inactivity and releases it on disconnect.

On Android 13+ the phone attaches one immutable hardware buffer directly
to a surface. The surface is positioned beside the contact, has no input
channel and cannot take touches or focus. It uses Android’s opacity check
with an alpha below the configured limit. There is no additional canvas
surface over the target. If the required window metadata or drawing
permission is unavailable the phone leaves the cursor hidden.

Single-finger input uses pointer ID `-4` and carries the low 32 bits of event
time in milliseconds in the action button. The Android patch accumulates
differences, clamps to the last 150 ms of Android uptime and resets on a new
down, clock regression or gap over one second. Hover uses mouse ID `-1`.
Cancelled touches also send an up to retire the pointer. Pressure maps to
0…65535. Scroll values are multiplied by 2048, rounded and clamped to i16.

### Device replies on the same socket

| Type | Message | Payload |
|---|---|---|
| 0 | Clipboard | Length u32 and UTF-8 text |
| 1 | Clipboard acknowledgement | Sequence u64 |
| 2 | UHID output | ID u16, length u16 and bytes |

The main mirror drains replies while clipboard sharing is disabled. With
sharing enabled it polls the Mac pasteboard every 0.5 seconds. Enabling
starts at the current change count. A phone write updates that count so it
does not get echoed by any window. Desktop windows receive copies and send
explicit pastes. Sequence zero requests no acknowledgement.

## 7. Wireless ADB

The browser distinguishes `_adb._tcp`, `_adb-tls-connect._tcp` and
`_adb-tls-pairing._tcp`. An advertisement alone gives no permission to
auto-mirror. The bundled adb handles pairing and transport authentication.
A code belongs to one selected pairing endpoint. The connection port can
differ from the pairing port.

The Connect window displays `WIFI:T:ADB;S:<service-name>;P:<password>;;`.
The name uses `aPhone-` and a random UUID prefix. The password is six decimal
digits including leading zeroes. The app matches that pairing service and
refreshes the QR credentials after pairing. The device monitor consolidates
verified transports by Android ID.

## 8. Display selection

[DisplayInfo](../Packages/ADBKit/Sources/ADBKit/DisplayInfo.swift) first reads
a compact `cmd display get-displays` summary, then falls back to filtered
`dumpsys window` and `dumpsys display` records when necessary. Internal panels
are ordered by state (ON, ON_SUSPEND, DOZE, DOZE_SUSPEND, OFF/UNKNOWN), then
by larger area and lower ID. A change in ID, size or rotation restarts the
stream inside the same Mac window.
