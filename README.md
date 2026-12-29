# CouchWatch

Check on your dog from iPhone Safari using a Mac you already have at home. Start monitoring before you leave, or put the Mac on standby and turn the camera on from your phone. The Mac can track visits to named areas and detect barking, whimpering and howling. Live video streams only when you open a live check.

![Camera setup with two editable areas, tracking intervals and sound controls](docs/images/setup.png)

*Both screenshots show the Mac interface with sample sessions and an illustrated camera feed.*

## Build and run

Use macOS 14 or later and Xcode with a Swift 5.10 or newer toolchain. The app uses Apple frameworks and has no external Swift package dependencies. Tailscale is optional for local use.

Run these commands from the repository root.

```sh
scripts/build-app
open CouchWatch.app
```

The build script creates an ad hoc signed app in `.build` and a shortcut at the repository root. Open the app bundle to load the dashboard, icon and camera and microphone permission descriptions. Quit any older copy before launching another build. macOS may ask again for permissions or Keychain access after an update.

If you have a release ZIP, choose the build for your Mac’s architecture, extract it and open **CouchWatch.app**. The development builds are ad hoc signed and lack Apple notarization. If macOS blocks a downloaded copy, build from source.

## Settings

Open **Settings** (⌘,) and select **General** to change your dog’s name, appearance, accent, title bar color and Dock icon visibility. Select **Monitoring** to adjust visit tracking, the check interval, sound detection and saved media. Both sections show the app version and a shortcut to the logs.

## Prepare a watch

1. In the **Camera** sidebar, choose a duration for the new session, then select **Prepare camera** at the bottom of the sidebar and allow camera access. If either sound detector is enabled, the Mac checks microphone permission next.
2. Position the Mac. With **Track visits** on, drag corners or edges to fit the couch. Choose **Add area** to place another outline, then name and color it. Choose the Mac preview orientation during preparation. It stays fixed during the session and does not affect the iPhone view or saved photos.
3. Choose a check interval from 2 to 30 seconds and turn on the sounds you want to detect. Setup and **Settings** share the same tracking and sound preferences. Both sound detectors default to off. Changes persist even if you cancel setup.
4. In the sidebar below the watch areas, you can still change the duration or choose **Until…** for a 24-hour Warsaw time within the next six hours. CouchWatch remembers the fixed duration and saves valid area layouts per camera and resolution. A specific end time applies once. Choose **Start monitoring** to begin now, **Standby** to let a paired iPhone start later, or **Cancel** to turn the camera off.

A fixed duration starts when the camera delivers its first fresh frame after you start monitoring from the iPhone. Standby can wait indefinitely while CouchWatch stays open and the same iPhone remains paired. You can close Safari while you wait. Choose **End standby** on the Mac to cancel remote start. Replacing the pairing, disabling access or quitting CouchWatch also cancels it. **Until…** sets a specific deadline for both standby and monitoring, even if the session never starts.

While monitoring, the Mac preview shows how often it scans. A dashed green box means a recognized dog is in a marked area. Yellow means the dog is outside. A dashed blue box labeled **Tracking shape** shows where the camera still sees the shape of a previously recognized dog. The box updates at the selected check interval.

Turn off **Track visits** for camera access without image recognition. Sound detection works independently. Leave the Mac on power with the lid open. Standby requests that macOS prevent idle sleep. It cannot wake a sleeping Mac. Test remote startup with the screen locked before leaving home.

## Connect an iPhone

1. Connect the Mac and iPhone to [Tailscale](https://tailscale.com/) with the same account. On the Mac choose **Set up iPhone → Start connection**. Follow any HTTPS approval prompt.
2. Scan the QR code in Safari. The QR pairs that browser automatically. Alternatively, open the plain dashboard address and enter the eight-digit code. Choose **Done** on the Mac.
3. Bookmark the clean address after pairing or use **Share → Add to Home Screen**. A green dot on the Mac means the dashboard recently checked in. The chain badge means the pairing is saved.

The bookmark opens the dashboard. The browser cookie proves the pairing. Use the same Safari profile to reconnect. If the Home Screen app uses a separate cookie store, pair there once. Pairing another browser replaces the previous one. **Resume connection when CouchWatch opens** restores dashboard access only. After restarting the Mac app, approve monitoring or standby again on the Mac.

If a control is missing after an update, reload Safari or reopen the Home Screen app. Check that the Mac says **Ready for your iPhone** or **Watch paused**, any selected deadline has not passed and Tailscale is connected. Use **Resume connection** if the Mac was offline at launch. A changed hostname, changed login or cleared cookie requires pairing again.

### Controls during a watch

The **Camera** sidebar and the **History** and **Settings** headers share the same session controls. **Pause** turns off the camera, microphone and live stream. **Resume** continues the session with its original deadline. **End session** finishes it. You can also use the paw menu or your paired iPhone. You can always pause and resume on the Mac without a paired phone.

On the Mac, open **Settings → Monitoring** to adjust detection during a session. This panel and the iPhone dashboard show **Track visits**, a check interval picker, **Barking** and **Whimpering & howling**. Mac changes update the saved preferences. Phone changes apply immediately and last through pauses. **End & return to standby** carries them into the next session without changing Mac defaults. Tap a status icon or sound badge at the top of the dashboard for an explanation.

### Ending a session

On the Mac or iPhone, **End session** offers two choices. Both save the session to History and turn off the camera and microphone. **End & return to standby** lets the same paired iPhone start a separate session with the same areas and detection settings. A fixed duration starts over. A specific **Until…** deadline still applies. **End & turn off** cancels remote start and keeps the pairing. You’ll need to prepare the camera on the Mac before another session. Automatic expiry never enables standby.

### Phone controls

| Action | What happens |
| --- | --- |
| Start monitoring / Start camera | Starts the watch approved in Mac standby with the reviewed areas and the selected duration or end time. |
| Watch live / End live | Opens or closes a stream. Ending live playback leaves monitoring running. |
| Pause | Closes the stream, camera and microphone while keeping the session open until its deadline. |
| Resume monitoring | Continues the same session until its original deadline. You can pause and resume repeatedly. |
| End session | Saves an active or paused session. Choose whether to return to standby or turn off remote start. |
| Track visits | Turn tracking on or off. With tracking on, select a check interval from 2 to 30 seconds. |
| Sound detection | Change barking and whimpering/howling independently. Enabling either requires existing Mac microphone permission. The phone cannot grant permission or prompt the Mac. |
| +30 min | Extends a locally started watch within the six-hour limit. |

Closing Safari leaves a watch running. To stop the camera, use **Pause** or end the session. Live audio requires a separate choice under **iPhone → Options → Sound for live checks**. Muting the phone changes playback only.

## Review a session

![History showing visits, a pause, sounds and entry and exit photos](docs/images/history.png)

Open **History** on the Mac or **Activity** on the phone. The picker shows **Current session** while running or paused and **Latest session** after the watch ends. The timeline freezes during a pause. When monitoring resumes, a pause icon marks the break and the clock labels skip ahead. Both tracks and the percentages use active monitoring time. Only categories with at least one second of activity appear in the summary. The scheduled end time stays the same.

- A direct move connects two areas. A walking dog marks a gap between visits. **Other place** means a dog was visible outside the marked areas. **Not detected** includes inconclusive checks and time with tracking off.
- Apple Vision checks individual frames and tries closer views when recognition is uncertain. A visit starts after two consecutive checks recognize a dog with at least 55% confidence and at least half its box inside the area. Time counts from the first of those checks. If your dog is already curled up and unrecognizable when monitoring starts, that earlier time stays **Not detected**.
- **Likely still on the couch** means the shape still matches a confirmed sighting. The same visit continues even if your dog is motionless. A shape alone can’t start a visit. Moving the camera, low contrast, changing light or a similar-looking cushion can affect the estimate.
- Three consecutive checks showing the dog elsewhere or the marked area back to its known empty appearance confirm departure. A move to another area waits for that departure confirmation so visits never overlap. CouchWatch learns the empty view only after seeing the dog clear of the area on three checks. If evidence stays inconclusive, the visit ends at the last supported sighting without a confirmed exit. Pausing, stopping or turning off tracking clears the visual references from memory.
- **Sounds** groups nearby detections of the same kind into episodes. The waveform marks barking, curved lines mark whimpering and a moon marks howling. On either device, select a marker below the visit bar to review an episode. A number groups nearby markers. Tap or click again to cycle through them. If tracking is enabled, barking can also save a photo when a dog is visible.
- Both sound detectors start off. **Save sound clips** defaults on and stores up to five seconds per detected episode when sound detection is enabled. Clips can include conversations or other room sounds. Recognition can be wrong and does not establish distress. There are no push alerts.

## Privacy and security

The dashboard listens on loopback. CouchWatch starts [Tailscale Serve](https://tailscale.com/docs/features/tailscale-serve) for private HTTPS on port 443. Certificate logs can reveal the Mac hostname. Keep public Funnel and router port forwarding off. Review tailnet access rules to limit which devices can reach the Mac. CouchWatch leaves those rules unchanged.

The app checks the requested hostname and Tailscale login. The QR carries a one-use token in the URL fragment. Pairing expires after two minutes or five failed attempts. A paired browser uses a Secure, HttpOnly, SameSite=Strict cookie. The Mac stores a verifier in Keychain when available. Control requests also check origin and a CSRF token. Use **Options → Disable access** to revoke pairing and stop the app-managed connection. A manually started Serve process must be stopped separately.

Detection runs on the Mac. The app keeps live media segments in memory and requires the visible dashboard to renew a 15-second stream lease. If video encoding fails, the dashboard can fall back to stills without live audio. CouchWatch does not save continuous video or audio.

The local history database is `~/Library/Application Support/DogCam/visits.sqlite`. This path is retained for existing installations. Protect access to your Mac account and backups. Entry photos and available clips are accessible to the paired browser. Exit photos are shown only in Mac History.

| History action | Retention |
| --- | --- |
| Finish | Visits and photos expire 24 hours after each visit. Remaining session data and clips expire 24 hours after the watch ends. |
| Archive | Hides the session from the phone and keeps remaining data for seven days from archiving. |
| Restore | Makes the session visible again for 24 hours from restoration. |
| Delete | Removes the session and its media from the app immediately. |

Use **History → •••** to manage finished sessions. Cleanup runs periodically and on launch. Archiving cannot recover expired items.

## Development

```sh
scripts/swift test
node scripts/test-dashboard.mjs
scripts/build-app --debug
open CouchWatchDebug.app
```

Node 20+ is only needed for the simulated dashboard tests. Run Swift tests on a Mac with access to the system H.264 and AAC encoders. The optional temporary Keychain test runs with `DOGCAM_TEST_KEYCHAIN=1 scripts/swift test --filter KeychainSmokeTests`.

In a debug build choose **Developer → Preview iPhone Dashboard** (⌥⌘P) for a WebView with sample data. In either build choose **Show Logs** (⌥⌘L) for camera, tracking, connection and energy diagnostics. The app retains the last 300 log entries in memory. **Test photo** runs detection locally without starting a watch.

### Package a release

Update the marketing version and numeric build in `Resources/Info.plist`. Both appear in Mac Settings and the dashboard footer. Run `scripts/package-release` to build for the current architecture, verify the extracted app signature and write a versioned ZIP and SHA-256 checksum under `dist/`. Attach those two files to the matching GitHub Release. Generated builds and local history are excluded from Git.
