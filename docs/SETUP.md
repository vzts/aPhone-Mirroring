# Using aPhone Mirroring

[Install](../README.md#install) · [Connect by USB or Wi-Fi](../README.md#connect) · [한국어](../README.ko.md)

## Connection fixes

- **No USB prompt.** Try a data cable, check whether Samsung’s **Settings › Security and privacy › Auto Blocker** is restricting USB commands, then try turning USB debugging off and on. If you need to reset trust, **Revoke USB debugging authorizations** removes all previously trusted computers. Reconnect and authorize your Mac.
- **Galaxy disconnects when locked.** Set **Developer options › Default USB configuration** to **Charging phone only**. When the app can change this for you, it asks once. To transfer files over the cable, select **Transferring files / Android Auto** after plugging in.
- **Mirroring won’t start.** The alert includes the phone’s reason. Keep the exact text and check [troubleshooting](TROUBLESHOOTING.md).

## Keyboard

Full mirrors use your Mac keyboard as a physical Android keyboard and hide
the phone’s on-screen keyboard by default. Use **⌘K**, **More › Show
on-screen keyboard** or **Settings › Mirroring** to change this preference
for all mirrors. If a field already has focus, tap it again after enabling
the keyboard. Closing the mirror restores the previous phone setting.

With **Show on-screen keyboard** off, touching the phone temporarily
restores its keyboard. Click or type in the mirror to switch back. The
first click can take a moment while Android switches input methods.
Leaving **Show on-screen keyboard** on keeps the phone keyboard available
even after a click in the mirror.

With the optional **aPhone Mac Input** companion installed, the main
mirror uses the Mac input source for text while the on-screen keyboard is
hidden. Standard Korean two-set composition runs on the Mac. **⌘A** ends
composition and selects the entire field. **Delete** then removes the
selection. **⌘L** cycles the Mac input source. Showing the on-screen
keyboard or closing the mirror restores the previous Android keyboard.

Without the companion, the phone interprets physical keys. **⌘L** cycles
Android’s language if the keyboards start out of step. Android controls
which languages are available and their order.

Desktop Mode windows type the same way, as a physical keyboard that follows
the Mac input source. When the on-screen keyboard is shown, it appears in
the desktop window you’re typing in.

For automation that sends Unicode text, enter the exact string you want,
such as **쿠팡이츠**. A sequence like **znvkd** stays in Latin letters.
When the Mac Input companion is editing, it commits the text directly.
Otherwise, the mirror pastes the text through the Android clipboard.
This replaces the phone’s clipboard even when clipboard sharing is off.

See [Mac Input](../Helpers/MacInput/README.md) for installation and removal.

## Copy and paste

Enable **Share clipboard with phone** in Settings to share text. The main
mirror watches for new copies on the Mac. In Desktop Mode, press **⌘V** to
send the current text. Copies from either phone window reach the Mac, and the
app skips automatic forwarding of those copies to other connected phones.
Turn off sharing before copying sensitive text.

## Cursor on the phone

With **Settings › Mirroring › Use custom cursor** on, move the pointer
inside the main mirror. The mint pointer appears on the Mac and on the
unlocked phone. It disappears from the phone when the pointer leaves,
the window loses focus or the pointer rests for about 2.4 seconds.
Switch the setting off to use the standard Mac pointer and hide the
phone cursor.

The phone cursor uses the bundled mirroring server on compatible Android
13+ devices. It needs no companion app or additional permission. The Mac
keeps its local pointer on older devices and on phones where the server
cannot create a non-touchable, translucent cursor. Desktop Mode targets
a separate display and leaves the phone screen alone.

If Android names `[BBQ] aPhone Mirroring Cursor` in a touch warning,
update the Mac app to 3.1.2 or later and reconnect. Until then, turn off
**Use custom cursor**. Leave Android’s touch protection enabled. Some
apps restrict input whenever another layer is visible. Hide the pointer
before using a protected screen directly on the phone.

## Scrolling and dragging

Use two fingers to scroll vertically on the trackpad. Hold **Option** for
smaller steps. A horizontal swipe follows your fingers and can change
direction before you lift them.

With a mouse, drag and release while moving to flick. To stop at a
specific spot, pause there briefly before releasing. Switching windows
cancels a held gesture.

## Sleep and the phone screen

When the phone sleeps and the mirror goes dark, click the mirrored screen
or press a key once to wake it. A click works even if another Mac window
has focus. That first click and any drag with it, or that first key, stay
off the lock screen. Unlock the phone as usual.

Choose **Device › Prevent sleep while mirroring** to keep Android awake
even on battery power. This applies to full phone mirrors and can increase
battery use. You can still lock the phone manually. The separate option
to turn off the physical panel leaves the mirror visible on the Mac.
Closing the mirror releases the wake lock. If the network goes silent,
the phone releases it after 30 seconds without a heartbeat.

## Mobile data with Tailscale

1. Connect the Mac and phone to the same tailnet. This mode uses the Mac app
   at `/Applications/Tailscale.app` and the phone’s Tailscale IPv4 address.
   Allow incoming connections from the Mac to the phone.
2. Connect the phone to aPhone Mirroring over USB or Wi-Fi first. Enable
   **USB debugging** and leave it on so Android can keep ADB running when
   Wi-Fi disconnects.
3. Open **Settings › Connection** (⌘,). Under **Tailscale**, choose **Set up…**
   and confirm **Enable and mirror**.
   The current mirror may briefly close while ADB restarts. Allow the Mac’s
   debugging request on the phone if prompted. Wait for **Connected** in
   the Tailscale section before unplugging USB or turning off Wi-Fi.
4. Leave mobile data and Tailscale on. For a manual retry, open
   **Settings › Connection** and click **Mirror**.
   **Save data on cellular only (no audio)** is on by default. When the
   phone uses mobile data, it targets 96 kbps video at up to 10 fps with a
   long edge of at most 1280 pixels and no audio transmission. Wi-Fi restores
   your normal quality and audio settings, including over Tailscale. Turn it
   off to keep your normal quality on mobile data.
   Switching networks may briefly pause the video as the encoder restarts.
   USB and local Wi-Fi mirrors keep the settings you chose.

Each Mac remembers one phone. When you set up the same phone on another Mac,
aPhone Mirroring reuses an open TCP debugging port in the 61000–65535 range
without closing it or restarting ADB.

### Automatic reconnection

Leave aPhone Mirroring running and enable **Settings › Connection › Start
mirroring when a phone connects**.

- **Switching between Wi-Fi and mobile data.** The app keeps Tailscale
  connected even when USB or Wi-Fi is available, so you can keep mirroring
  when you leave Wi-Fi range.
- **Tailscale off or unreachable.** If there’s no USB or wireless debugging
  connection, the app looks for the phone on the same Wi-Fi. It tries only
  private addresses that Android advertises over mDNS (`_adb._tcp`) with the
  saved TCP port. It keeps the connection only if the Android ID matches.
- **Phone restarted.** Leave **USB debugging** on and reconnect over USB or
  **Wireless debugging**. If the TCP port has closed, the app reopens the
  saved port automatically. You don’t need to repeat setup.

### Turning off TCP debugging

**When finished, choose Settings › Connection › Turn off TCP debugging.** Closing the
window or quitting the app leaves the phone’s TCP debugging port open.
Tailscale encrypts traffic through the tunnel, but Android can also accept
connections to this port on other networks, where legacy ADB traffic is
unencrypted. Use trusted networks and only authorize your own Mac.
If the phone is unreachable, reconnect over USB to turn off TCP debugging.
If several Macs share the port, turning it off closes it for all of them.

## Notifications

Enable **Settings › General › Show phone notifications on this Mac**. The bridge posts notifications locally to Notification Center and updates them in place. Clicking a notification opens its app on the phone. Dismissing it on the phone removes it from the Mac. The bridge requires no separate Android app.

## Updates and languages

Use **Check for Updates…** at any time. The app shows what changed and opens the download when a new version is available. Select **Don’t tell me about new versions** to silence update prompts.

The app is available in English, 한국어, 日本語, 简体中文, 繁體中文, Español, Français, Deutsch, Português (Brasil), Русский and Italiano.
