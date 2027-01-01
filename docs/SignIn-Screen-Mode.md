# Sign-in screen mode (experimental)

With this mode installed, a Mac can use the iMac as a display while the iMac
shows its sign-in window, with nobody logged in. The iMac stays locked: the
Receiver only covers the sign-in window while a session runs.

Nothing is installed by default. The mode is a single macOS LaunchAgent file
that you install and remove from the Receiver's menu.

## Requirements

- TargetBridge Receiver 4.0 in **Applications**, opened there at least once
  while logged in, so macOS has cleared the download quarantine. **Install…**
  refuses a Receiver anywhere else: macOS starts the app at the sign-in
  window before anyone has logged in, so it must be in a place that only
  administrators can change.
- **Signing with your own certificate** (see
  [Sender signing](Sender-Signing.md#keep-permissions-on-your-own-macs-sign-after-installing))
  is recommended, and needed if the macOS firewall is on (System Settings →
  Network → Firewall). The mode itself needs no privacy permissions, because
  the iMac's keyboard and mouse aren't used. But the firewall asks whether to
  allow incoming connections for a new app, and nobody can answer that at the
  sign-in window, so connections are blocked. With the downloaded ad-hoc
  signature every update counts as a new app; with your own certificate the
  firewall keeps the answer you gave once while logged in. With the firewall
  off, the mode works without your own signing.
- An administrator account on the iMac, for installing and removing the mode.
- **FileVault:** after a restart, FileVault asks for the password before
  macOS starts and then logs you in directly, so the mode can't run then. It
  works once you **log out** (Apple menu → Log Out…). Locking the screen is
  not enough: macOS does not let apps draw over the lock screen.

## Install

1. In the Receiver's menu bar icon choose **Sign-in screen mode
   (experimental) → Install…**
2. Enter an administrator name and password.
3. A short note explains how to use the mode; it is also available later
   under **Sign-in screen mode (experimental) → How to use…**
4. Log out of the iMac. From now on, every time the iMac shows the sign-in
   window, a second Receiver runs there in the background.

## Use

- On the Mac, connect as usual (or use *Connect automatically* / *Keep
  alive*). The picture appears above the sign-in window.
- The iMac's keyboard and mouse never control the Mac in this mode, so
  nobody at the locked iMac can use your Mac.
- The Mac gets a picture and sound on the iMac and nothing else: mouse,
  keyboard and clipboard data from the connected device are ignored, and so
  are its changes to the iMac's volume, brightness, Night Shift and True
  Tone. The iMac keeps the volume and brightness it had at the sign-in
  window.
- **Esc or a double-click on the iMac** ends the session: the sign-in window
  is back, the Mac shows *Session ended on the receiver*, and the iMac
  refuses new sessions for 5 minutes, so you can sign in. Keep alive does
  not reconnect after this.
- When someone logs in, the sign-in screen Receiver quits and the normal
  Receiver takes over; the Mac's session drops and reconnects if Keep alive
  is on.

## Start-up and logging in

- The sign-in screen Receiver waits **20 seconds** after the sign-in window
  appears before it loads its graphics and video code, at the lowest
  priority, so the Mac finishes starting up first. A Mac can connect after
  that.
- If someone logs in during those 20 seconds (or FileVault logs in
  automatically after a restart), it quits without having loaded anything.
- When someone logs in later, it quits at once instead of making macOS wait
  for it, and while no session runs it sleeps at background priority.
- Installations from before this version: choose **Uninstall…** and
  **Install…** once, so the LaunchAgent also tells macOS to wait at most
  5 seconds (instead of 20) for it when someone logs in, and so the log moves
  out of the shared temporary folder. The other improvements, including the
  ignored input from the network, apply after updating the Receiver app
  alone.
- If start-up still seems slow, the instance's log is in
  `/Library/Logs/TargetBridge/SignInScreen.log`.

## Uninstall

Choose **Sign-in screen mode (experimental) → Uninstall…** and enter an
administrator password. This stops the sign-in screen Receiver, and only
that one process, and removes
`/Library/LaunchAgents/com.targetbridge.receiver.signin.plist` and the log;
the sign-in window behaves exactly as before.

Without the Receiver, the same in Terminal:

```bash
sudo pkill -f -- '/TargetBridgeReceiver( .*)? --login-window( |$)'; sudo rm -f /Library/LaunchAgents/com.targetbridge.receiver.signin.plist
```

## How it works

- The LaunchAgent has `LimitLoadToSessionType` `LoginWindow`, so macOS
  starts it only at the sign-in window, never inside a user's session. It
  runs `TargetBridge Receiver --login-window`.
- In that mode the Receiver has no menu bar icon and no waiting screen. Its
  window exists only during a session, at the shielding window level above
  the sign-in window, and may appear before login
  (`canBecomeVisibleWithoutLogin`).
- It checks every 2 seconds whether a user has logged in and then quits.
- Packets that would operate the iMac or change its settings (input events,
  input control, clipboard, volume, brightness, display tweaks) are dropped
  before they are handled.
- Log: `/Library/Logs/TargetBridge/SignInScreen.log`. **Install…** creates
  the folder so that only the system can write to it; everyone can read the
  log.

## Security: known limitations

Install this mode only if you trust every device on the networks the iMac is
connected to, and uninstall it when you don't need it. The points below come
from a review of the code; they were not tested on real hardware.

- **Any device that can reach the iMac can connect.** The Receiver starts
  before anyone logs in and listens on all network interfaces, not only
  Thunderbolt. It does not check who connects: there is no pairing, password
  or encryption. Such a device can show its picture above the sign-in window
  and play sound, until someone ends the session with Esc or a double-click
  on the iMac. It cannot operate the iMac (see below).
- **The installer checks the app's location, not its signature.** It accepts
  a Receiver in **Applications** only, but does not verify who signed it.

Closed in this version:

- Mouse, keyboard and clipboard data from the network, and changes to the
  iMac's volume, brightness, Night Shift and True Tone, are ignored in this
  mode. Before, only the iMac's own keyboard and mouse were turned off as a
  control for the Mac, not the other direction.
- The log is in `/Library/Logs/TargetBridge`, which only the system can write
  to, instead of the shared temporary folder. Reinstall the mode once to move
  it.
- **Install…** refuses a Receiver outside **Applications**, and
  **Uninstall…** stops only the sign-in screen Receiver instead of every
  process whose command line contains `--login-window`.

Possible future improvements:

- Pair Sender and Receiver, so that only known Macs can connect.
- Accept connections only over Thunderbolt or another direct cable, at least
  as an option.
- Let the installer check the app's signature.

## Status

Experimental and untested on real hardware so far. Apple supports programs at
the sign-in window only with restrictions; if the picture doesn't appear or
the double-click doesn't work, please report it with the log above.
