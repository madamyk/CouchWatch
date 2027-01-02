# ![CouchWatch](docs/images/banner.png)

Check on your dog from iPhone Safari using a Mac you already have at home. Save your camera view once, then start monitoring from the Mac or your paired iPhone. The Mac can track visits to named areas and detect barking, whimpering and howling. Live video streams only when you open a live check.

[Download CouchWatch for Mac](https://github.com/madamyk/CouchWatch/releases/latest) · [Camera setup](#prepare-a-watch) · [iPhone dashboard](#connect-an-iphone) · [Activity](#review-a-session)

*Screenshots use sample sessions and an illustrated camera feed.*

## Build and run

Use macOS 14 or later and Xcode with a Swift 5.10 or newer toolchain. Swift Package Manager downloads the pinned [Sparkle](https://sparkle-project.org/) framework on the first build. Tailscale is optional for local use.

Run these commands from the repository root.

```sh
scripts/build-app
open CouchWatch.app
```

The build script creates an ad hoc signed app in `.build` and a shortcut at the repository root. Open the app bundle to load the dashboard, icon and camera and microphone permission descriptions. Quit any older copy before launching another build. macOS may ask again for permissions or Keychain access after an update.

For a GitHub release, extract the universal ZIP and move **CouchWatch.app** to Applications before opening it. The same ZIP works on Apple Silicon and Intel. Releases are ad hoc signed and lack Apple notarization. If macOS blocks a downloaded copy, build from source.

### Software updates

Install the first Sparkle-enabled release manually. Packaged releases check GitHub for updates about once a day, even when CouchWatch runs in the background. If a check is overdue, Sparkle checks on the next launch. By default Sparkle downloads signed updates in the background and installs them on quit. When an update is ready to install, a dot appears beside **Settings**. Open **Settings → Software updates** to review it, change update preferences or read the release notes. You can also choose **Check for Updates…** from the app or paw menu. Local builds from `scripts/build-app` omit the update feed to protect development copies.

Downloads can continue while monitoring. CouchWatch blocks update restarts during camera setup, active and paused sessions, and while a final save is pending. If a watch starts while the update window is open, finish the watch and select the update again. A normal quit still ends monitoring. After updating the Mac, refresh the iPhone dashboard to load the new version.

## Settings

Open **Settings** (⌘,) to see **General** and **Monitoring** side by side. Monitoring continues while Settings is open. Return to Camera to see the live preview. General includes your dog’s name, appearance, Dock visibility, display settings and talk volume. Monitoring includes automatic visit tracking, sound detection, iPhone notifications and saved media.

![General and Monitoring settings side by side, with theme previews, detection settings and iPhone alerts](docs/images/settings.png)

## Prepare a watch

1. In **Camera**, select **Prepare camera** and allow camera access. If either sound detector is enabled, the Mac checks microphone permission next.
2. Position the Mac. Drag corners or edges to fit the couch. Choose **Add area** to place another outline, then name and color it. **Mirror preview** in setup and in **Settings** changes only the Mac preview. It does not affect the iPhone view or saved photos.
3. Choose **Save** to store the areas for this camera and resolution or **Cancel** to discard area edits. Both close the preview. Saving keeps standby on if it was already on.
4. On the main **Camera** screen, choose **Track area visits** and the sounds you want to detect, then choose **Start monitoring**. Both sound detectors default to off. To allow remote starts without starting a session, choose **Enable standby** from the Mac paw menu.

Hover over **Track area visits** or its switch to see the saved layout, area names and how tracking works. A filled camera icon indicates a setup preview. During an active session, the **Camera** tab shows a small monochrome **LIVE** badge below the camera icon while the Mac receives fresh frames. Adjust detection here and choose **Start monitoring** on either device. Use **Edit camera view** to move an outline or check the framing. If the camera or resolution changes, CouchWatch stops startup and asks you to review the areas.

Standby has no deadline. You can close Safari while you wait. On the Mac or iPhone, choose **Start monitoring** or **Start camera**, pick a duration or use **Until…** for a Warsaw time within the next six hours, then press **Start**. The timer begins when the Mac accepts the start, including camera warm-up. Canceling the picker leaves the session unstarted. The last fixed duration confirmed on the Mac is suggested on both devices. An iPhone choice applies only to that session.

To stop waiting for the phone, choose **End standby** from the Mac paw menu. Use **Enable standby** to restore it or start a new session on the Mac.

By default, CouchWatch lets macOS dim, lock and turn off the display while monitoring continues. **Keep display awake** in **Settings → General → Mac preferences** prevents idle display sleep during sessions started on this Mac. Pausing or ending a session releases the display. Starting or resuming from the phone never requests a lit display.

During monitoring, the Mac camera sidebar and the iPhone dashboard show the current target check rate. Hover over the rate on the Mac or tap it on the phone for details. The energy label estimates the relative cost of pet recognition from its frequency. It excludes streaming, sound detection and other power use.

For a live comparison, open **Show Logs → Energy** on the Mac. Each full minute with unchanged tracking, sound and streaming settings shows app CPU and estimated process power in milliwatts when available. **No pet detected** and **Active tracking** each appear after at least five seconds in that state during the minute. The app combines separate periods in the same state and includes resting and retries only in the overall reading. Compare several minutes with the same preview, sound and streaming settings. These estimates exclude power used outside the app process, including the display and camera hardware.

CouchWatch checks immediately when monitoring starts. When no pet is detected and no visit or recent sighting needs verification, it searches every 10 seconds. This reduces recognition work but can delay entry alerts by about 10 seconds or miss a short visit. During an ignored break with no pet in view, it checks every two seconds for a return.

From the first sighting and during movement, it follows the dog on preview frames (up to 10 per second) and runs recognition about twice a second. After five quiet seconds it returns to two-second checks. During a confirmed visit the gap grows to 10 seconds after two minutes of stillness and 20 seconds after five minutes. A small grayscale comparison around the dog continues at least twice a second while resting so movement can trigger an earlier check. These are target rates and can vary with Mac performance.

In the Mac preview, a dashed green box means a recognized dog is in a marked area. Yellow means the dog is outside. A dashed blue box labeled **Tracking shape** shows where the camera still sees the shape of a previously recognized dog. The box updates on recognition checks. The sidebar shows the target recognition rate during search, active tracking and rest.

Turn off **Track area visits** for camera access without image recognition. Sound detection works independently. Leave the Mac on power with the lid open. While waiting for your paired iPhone, standby requests that macOS prevent idle system sleep. It cannot wake a sleeping Mac. Test remote startup with the screen locked before leaving home.

## Connect an iPhone

1. Connect the Mac and iPhone to [Tailscale](https://tailscale.com/) with the same account. On the Mac choose **Set up iPhone → Start connection**. Follow any HTTPS approval prompt.
2. Scan the QR code in Safari. The QR pairs that browser automatically. Alternatively, open the plain dashboard address and enter the eight-digit code. Choose **Done** on the Mac.
3. Bookmark the clean address after pairing or use **Share → Add to Home Screen**. A green dot on the Mac’s iPhone button means the dashboard recently checked in. The chain badge means the pairing is saved.

The bookmark opens the dashboard. The browser cookie proves the pairing. Use the same Safari profile to reconnect. If the Home Screen app uses a separate cookie store, pair there once. Pairing another browser replaces the previous one. **Resume connection when CouchWatch opens** is selected by default for new managed pairings. With a saved camera view and camera permission, reconnecting restores standby for the same pairing. A replacement browser needs fresh approval. Enable standby for it from the Mac paw menu or save the view again.

If a control is missing after an update, reload Safari or reopen the Home Screen app. Check that the Mac says **Standby** or **Watch paused** and Tailscale is connected. Use **Resume connection** if the Mac was offline at launch. A changed hostname, changed login or cleared cookie requires pairing again.

### Sharing a Mac with another Tailscale service

Leave the other service running. For a new pairing, **Set up iPhone** checks existing Serve and Funnel routes and suggests an unused **HTTPS port**. It starts with 443 and tries 8443, 9443 and 10443 if needed. You can enter another unused port before choosing **Start connection**. If your tailnet restricts ports, check that the iPhone can reach the selected TCP port on this Mac. CouchWatch leaves existing routes and access rules unchanged.

Only share a hostname with trusted services. [Browsers share cookies across ports](https://www.rfc-editor.org/rfc/rfc6265#section-8.5), so another HTTPS service on the same hostname could receive the pairing cookie. Use a separate hostname if you don't trust every service there.

The QR code includes the port automatically. Save the full dashboard address, including any port such as `:8443`. Reconnects stay on the paired port. If it becomes occupied, choose **Check again** after it becomes available. To switch ports, choose **Options → Forget paired iPhone** while disconnected or **Disable access** while connected. Pair again and replace your bookmark or Home Screen shortcut.

For manual setup, check `tailscale serve status` first and use the command shown in setup. The HTTPS port faces the iPhone. The local dashboard still uses `127.0.0.1:8080`.

### Controls during a watch

<p align="center">
  <img src="docs/images/iphone-controls.png" width="42%" alt="iPhone dashboard with the current sighting, Watch live button, session controls and detection settings">
  &nbsp;
  <img src="docs/images/iphone-activity.png" width="40.5%" alt="iPhone Activity showing time by area, sound markers and the entry photo for a selected visit">
</p>

The **Camera** sidebar and the **Activity** and **Settings** headers share the same session controls. **Pause** turns off the camera, microphone and live stream. **Resume** continues the session with its original deadline. **End session** finishes it. You can also use the paw menu or your paired iPhone. You can always pause and resume on the Mac without a paired phone.

On the Mac, open **Settings → Monitoring** to adjust detection during a session. On the iPhone, expand **Monitoring settings** below the session controls. Both panels show **Track area visits**, **Barking** and **Whimpering & howling**. Mac changes update the saved preferences. Phone changes apply immediately and last through pauses. Standby carries them into the next session without changing Mac defaults. Tap the status icon or **Listening** at the top of the dashboard for details.

### Ending a session

On the Mac or iPhone, **End session** turns off capture immediately and saves the session to Activity in the background. CouchWatch returns to standby once the save succeeds. The same happens when the session timer expires. The next session uses the same areas. Choose a new duration or end time each time you start. Ending early clears the **Until…** deadline.

If the final save fails, the camera and microphone still turn off. CouchWatch keeps the pending changes in memory. Resolve the storage problem and choose **Retry save** on the Mac. A retry preserves the original stop time and leaves remote start off. If you quit with unsaved changes, CouchWatch lets you retry, cancel quitting or quit without saving.

### iPhone notifications

On iOS 16.4 or later, use Safari’s **Share → Add to Home Screen** and open CouchWatch from its icon. On the paired dashboard, tap **Enable notifications** and allow the iOS prompt. Dismiss the card with **×** to decide later. Tap the bell beside the connection status to reopen it, send a test or turn off alerts. **Send test** waits ten seconds so you can lock the phone. Check Notification Center to confirm delivery.

The Mac’s charge appears below **Connected** only while running on battery. Below 10%, the dashboard also shows a warning. Both disappear when you plug in. If notifications are enabled and unmuted, CouchWatch sends one push when the Mac is both low and running on battery, including when you unplug it below 10%. The Mac checks every 15 seconds while paired, even between sessions. Connecting power or reaching 10% resets the alert. Restarting CouchWatch while the battery is low can send another alert.

The Home Screen app checks its notification registration with the Mac when you reopen it. If you see **Notifications disconnected**, tap **Reconnect notifications** to replace the old registration with this iPhone’s. Active mutes carry over. If the check fails, verify the connection to your Mac and tap **Check again**.

Tap the bell to mute all alerts for **15 min**, **1 hour** or **This session**. A crossed-out bell on the phone and in Mac settings shows the mute is active. Session mutes continue through pauses and end when the session finishes. Timed mutes survive app restarts and apply across sessions until the time shown on your phone. Tap **Unmute notifications** to resume early. Monitoring and Activity continue, and muted events never trigger catch-up notifications.

For fewer interruptions, open the bell and turn on **Limit dog alerts to one every 5 minutes**. The first dog alert starts a shared five-minute cooldown for all sounds and area entries within that session. Events during the cooldown still appear in Activity. The Mac skips those pushes entirely, even when the dashboard is closed. Battery warnings and tests are separate. The limit defaults to off.

The Home Screen app tries to keep only the latest dog alert in Notification Center. Some iOS versions may still stack alerts or play a sound for each delivery. An alert describes an event. Tap it to check the current status. On supported iPhones, monitoring and alert switches can give a light tap when you toggle them.

On standby, use **Notify on entry** below sound detection on either device. Each switch matches a saved area by name and colour. Changes sync through the Mac and persist across sessions. Turning off **Track area visits** disables these switches and preserves your choices. The bell controls notification delivery separately.

You can also choose alerts in **Settings → Monitoring → iPhone notifications** on the Mac. Barking and whimpering/howling alerts are selected by default. You must also enable the corresponding sound detectors, which start off. Area alerts are opt-in for each named area in the current camera layout. After an upgrade, an alert shared by multiple default areas stays enabled only on the last configured layout. A confirmed entry, including a direct move into a selected area, can send an alert. Exits and unconfirmed sightings stay quiet. Each sound type and each area has its own one-minute cooldown during a session.

Keep CouchWatch running and connected on the Mac. The dashboard can be closed. The Mac sends encrypted text through Apple’s Web Push service. Alerts can show your dog’s name or area name on the Lock Screen. Photos and audio stay out of notifications. The Mac saves the subscription and signing key with the pairing in Keychain. Turning off alerts, replacing the pairing or disabling access stops future alerts. Opening the dashboard from a notification still requires Tailscale and the paired browser.

### Phone controls

| Action | What happens |
| --- | --- |
| Start monitoring | Set visit tracking and sound detection for this session, choose a duration or end time, then tap **Start**. The Mac keeps its saved defaults. |
| Show activity | Review previous sessions on standby. Activity opens automatically during active and paused sessions. |
| Watch live / Close live preview | Tap the × in the upper-right corner of the video to close it. Monitoring continues. |
| Full screen | Turn the iPhone sideways or tap the lower-left corners icon. Turn upright or tap the icon again to return to the dashboard without ending the live check. |
| Hold to talk | During a live check, record a voice message for your dog and release to play it on the Mac. |
| Video message | Tap the camera beside **Hold to talk** to record a short selfie video for full-screen playback on the Mac. |
| Pause | Closes the stream, camera and microphone while keeping the session open until its deadline. |
| Resume monitoring | Continues the same session until its original deadline. You can pause and resume repeatedly. |
| End session | Saves an active or paused session and returns to standby. |
| Track area visits | Turn automatic visit tracking on or off. |
| Ignore short breaks | Defaults to 20 seconds. In Mac Settings → Monitoring, choose Off or a duration from 5 seconds to 3 minutes. Returning to the same area within the limit keeps one visit, including the break, without another entry alert. Longer breaks preserve the original end time. A confirmed visit elsewhere or a pause ends the visit. |
| Sound detection | Change barking and whimpering/howling independently. Enabling either requires existing Mac microphone permission. The phone cannot grant permission or prompt the Mac. |
| +30 min | Extends a locally started watch within the six-hour limit. |

Switching apps or locking the iPhone closes the live connection while monitoring continues on the Mac. Return to the same open dashboard to resume automatically, muted, if the same session is still running and no other viewer has taken over. If camera frames are temporarily stale when you return, CouchWatch waits up to ten seconds for fresh frames. Tap × before leaving to keep the preview closed. If iOS reloads the page, tap **Watch live** again.

Closing Safari leaves a watch running. To stop the camera, use **Pause** or end the session. Every live preview starts muted. Tap the speaker in the lower-right corner of the video to hear the room or mute it again. The speaker appears when the stream includes audio. Muting affects only playback on the iPhone. Audio still travels with the live stream when enabled.

CouchWatch asks iOS to keep the screen awake while a live check is open, including in the dashboard. Closing the preview or leaving the app releases the request. Power saving or browser settings may still allow the screen to lock. Full screen fills the available window, so Safari may still show its toolbar.

On the Mac, **iPhone → Options → Sound for live checks** defaults to **With sound detection**, which shares the microphone while either dog sound detector is listening. Choose **Off** to keep detection local during live checks or **Every live check** to include audio even with detection off. CouchWatch preserves any previous explicit On or Off choice. Saving short sound clips is a separate setting.

### Talk to Your Dog

Choose **Watch live** on the paired iPhone. Press **Hold to talk** below the video and allow Safari to use the microphone. If the permission prompt interrupts the first hold, press again. Wait for **Recording**, speak, then release to send. Slide off the button to cancel. Messages send automatically at 10 seconds. Keep the live check open until playback finishes. Closing the live preview stops playback.

Set **Talk volume** below **Hold to talk** or in **Settings → General → Talk volume** on the Mac. Both sliders share one setting on the Mac, starting at 60%. Click **Preview** in Mac settings to play a short chime. A preview doesn’t record a message or add an Activity marker.

Messages and previews use the Mac’s built-in speakers even when headphones are selected. CouchWatch temporarily sets the speaker volume and unmutes the speakers, then restores both settings when playback finishes or stops. Other sounds playing through those speakers share the temporary volume. If the built-in speakers are unavailable, playback fails without switching to another output. A change to headphones on the same output stops playback. CouchWatch only restores volume and mute while that output is connected to the internal speakers.

Voice messages work while the Mac is locked with its display off as long as the Mac stays awake. Both message types work with live room sound and dog sound detection turned off.

**Video messages** require an unlocked Mac with its main display awake. Tap the camera beside **Hold to talk** and allow camera and microphone access. Check the full frame in the mirrored selfie preview, then press **Hold to record video**. Release to send or slide off to cancel. Recording sends automatically after 10 seconds. The preview stays open between messages, including after a canceled recording. The microphone track is disabled between holds. Tap the camera again to return to voice mode.

The dashboard remembers your camera choice in this browser. Closing the live check, leaving the dashboard or locking the Mac stops the camera. If video is selected, the preview reopens automatically when the live check is visible and the Mac is available again. Safari may ask for permission again.

The video plays once, full screen on the Mac’s main display, with black borders as needed. Click anywhere on the video to dismiss it. The phone confirms playback once the first frame is ready and playback is advancing. Keep the live check open to watch your dog’s reaction. If the camera icon shows a lock, tap it for an explanation. **Keep display awake** can prevent idle display sleep when you start monitoring on the Mac. It doesn’t unlock the Mac or override lock policies. Only leave your Mac unlocked in a location where you trust everyone with physical access.

CouchWatch checks the console session and display before opening the phone camera, before playback and during playback. A detected lock, user switch or display sleep cancels video. Closing the live check aborts pending uploads. A separate timer pauses playback if the Mac interface stops responding for half a second. Unlocking won’t replay a canceled message. macOS lock notifications and the lock flag in the session dictionary are undocumented, so lock detection is best effort. If session or display information is unavailable, CouchWatch disables video.

CouchWatch mutes the iPhone’s room audio while recording. During playback and for a short time afterward, the Mac feeds silence to live audio, dog sound detection and saved clips. Dog sounds during that time can be missed. Voice and video messages travel over the paired HTTPS connection. CouchWatch processes them in memory and saves only the playback timestamp and message type. **Activity → Sounds** shows a microphone for **You spoke** and a video camera for **You sent a video**.

## Review a session

![Activity showing visits, a pause, sounds and entry and exit photos](docs/images/activity.png)

Open **Activity** on the Mac or phone. The picker shows **Current session** while running or paused and **Latest session** after the watch ends. On the iPhone, drag across the timeline to review a moment, or tap a visit thumbnail to open its entry photo. Use the arrows to browse earlier or later entries in that session. Tap the expand icon to fill the screen and pinch to zoom. The timeline freezes during a pause. When monitoring resumes, a pause icon marks the break and the clock labels skip ahead. Both tracks and the percentages use active monitoring time. Only categories with at least one second of activity appear in the summary. The scheduled end time stays the same.

- A direct move connects two areas. A walking dog marks a gap between visits. **Other place** means a dog was visible outside the marked areas. **Not detected** includes inconclusive checks and time with tracking off.
- **Minimum pet confidence** in **Settings → Monitoring → Detection** adjusts the visual recognition threshold from 0% to 100% in one-point steps. Lower values can increase false alerts. Release the slider to apply and save the value, or reset to 55%. This affects both animal modes and photo tests.
- To test whether misclassification causes missed visits, enable **Settings → Monitoring → Detection → Count any animal as my pet**. The tracking log shows the selected animal label and confidence. Other pets can trigger visits and alerts while this is on. The setting persists across launches.
- Apple Vision checks individual frames and tries closer views when recognition is uncertain. By default, a visit starts after two consecutive checks recognize a dog with at least 55% confidence and at least half its box inside the area. Time counts from the first of those checks. If your dog is already curled up and unrecognizable when monitoring starts, that earlier time stays **Not detected**.
- If two dogs are visible, either can count toward the same visit. CouchWatch shows one box and records one visit at a time. If dogs occupy different areas, it stays with the current visit or pending entry while that area still has a recognized dog. Within that area it prefers the dog closest to the tracked position by box overlap. Otherwise it chooses the strongest detection in a marked area. It can’t tell dogs apart, even when you’ve set a name. If Vision sees only one dog, only that detection counts.
- **Likely still on the couch** means the shape still matches a confirmed sighting. CouchWatch follows changes in position and shape between checks. It compares the new box with the coat and background from a recognized frame, allowing for a turn or a change in posture. The same visit can continue through a nap. A shape alone can’t start a visit or trigger an arrival alert. Moving the camera, low contrast, changing light or a similar-looking cushion can affect the estimate.
- Departure takes at least three consistent checks over about four seconds, showing the dog elsewhere or the marked area back to its known empty appearance. A move to another area waits for that departure confirmation so visits never overlap. CouchWatch learns the empty view only after seeing the dog clear of the area on three checks. If evidence stays inconclusive, the visit ends at the last supported sighting without a confirmed exit. Pausing, stopping or turning off tracking clears the visual references from memory.
- **Sounds** groups nearby detections of the same kind into episodes. The waveform marks barking, curved lines mark whimpering and a moon marks howling. On either device, select a marker below the visit bar to review an episode. A number groups nearby markers. Tap or click again to cycle through them. On iPhone, tapping a marker opens the list and scrolls to the selected episode. Tap a row with a play icon to hear its clip. If tracking is enabled, barking can also save a photo when a dog is visible.
- Both sound detectors start off. **Save sound clips** defaults on and stores up to five seconds per detected episode when sound detection is enabled. Clips can include conversations or other room sounds. Recognition can be wrong and does not establish distress.

## Privacy and security

The dashboard listens on loopback. CouchWatch starts [Tailscale Serve](https://tailscale.com/docs/features/tailscale-serve) for private HTTPS on the selected port (443 by default). Certificate logs can reveal the Mac hostname. Keep public Funnel and router port forwarding off. Review tailnet access rules to limit which devices can reach the Mac. CouchWatch leaves those rules unchanged.

The app checks the requested hostname, port and Tailscale login. The QR carries a one-use token in the URL fragment. Pairing expires after two minutes or five failed attempts. A paired browser uses a Secure, HttpOnly, SameSite=Strict cookie. The Mac stores a verifier in Keychain when available. Control requests also check origin and a CSRF token. Use **Options → Disable access** to revoke pairing and stop the app-managed connection. A manually started Serve process must be stopped separately.

Detection runs on the Mac. The app keeps live media segments in memory and requires the visible dashboard to renew a 15-second stream lease. If video encoding fails, the dashboard can fall back to stills without live audio. CouchWatch does not save continuous video or audio.

An independent timer requests camera and microphone shutdown at the capture deadline, if capture permission is lost or if the Mac app stops checking in for 10 seconds. A long system sleep can therefore end a watch. Slow storage does not delay a stop request. If scheduled detections or writes fall too far behind, monitoring stops. Check Activity on the Mac before starting again.

The dashboard checks status every two seconds while visible. It loads the session list when it changes and fetches details for the selected session. The Mac limits concurrent history requests and rate-limits reports, media and controls separately. A temporary HTTP 429 means the dashboard should retry later.

Only one copy of CouchWatch can use Activity at a time. If **Activity unavailable** appears, monitoring stays off. Quit any other running copy, resolve any storage error shown on the Mac and select **Retry opening Activity** in the Camera sidebar.

The local history database is `~/Library/Application Support/DogCam/visits.sqlite`. This path is retained for existing installations. Protect access to your Mac account and backups. Entry photos and available clips are accessible to the paired browser. Exit photos are shown only in Mac Activity.

| Activity action | Retention |
| --- | --- |
| Finish | Visits and photos expire 24 hours after each visit. Remaining session data and clips expire 24 hours after the watch ends. |
| Archive | Hides the session from the phone and keeps remaining data for seven days from archiving. |
| Restore | Makes the session visible again for 24 hours from restoration. |
| Delete | Removes the session and its media from the app immediately. |

Use **Activity → •••** to manage finished sessions. Cleanup runs periodically and on launch. Archiving cannot recover expired items.

## Development

```sh
scripts/swift test
node scripts/test-dashboard.mjs
scripts/build-app --debug
open CouchWatchDebug.app
```

Use Node 20+ for dashboard tests and release automation. Run Swift tests on a Mac with access to the system H.264 and AAC encoders. The optional temporary Keychain test runs with `DOGCAM_TEST_KEYCHAIN=1 scripts/swift test --filter KeychainSmokeTests`.

Run `scripts/swift test --filter WorkloadTests` for accelerated frame traffic, a blocked UI, delayed storage and request bursts. These tests use simulated devices. To measure physical shutdown latency and memory use, profile a long watch on the target Mac with Instruments.

In **CouchWatch Debug**, choose **Developer → Record Next Session to File** before starting a watch, or **Record Session to File** during one. The next watch can also start from a paired iPhone. Setup preview is excluded. **REC** indicates recording. Choose **Stop Recording** to finish without ending the watch. Pausing or ending also finishes the file. Recording is off again on resume.

**Show Last Recording in Finder** reveals the silent H.264 movie in `~/Movies/CouchWatch Debug/`. These are unmirrored camera frames (up to 10 fps) without overlays. A matching `.jsonl` file contains one row per processed camera frame. `seconds` is movie time, `encoded` indicates whether the encoder accepted that frame, and `trackedBox` is the follower’s estimate before recognition. Boxes use normalized top-left coordinates [[x,y],[width,height]]. Only rows with `checked: true` ran recognition. Their `hits` are accepted candidates before visit selection. Both files are separate from Activity and remain until you delete them. Allow roughly 720 MB per hour.

In a debug build choose **Developer → Preview iPhone Dashboard** (⌥⌘P) for a WebView with sample data. In either build choose **Show Logs** (⌥⌘L) for camera, tracking, connection and energy diagnostics. The app retains the last 300 log entries in memory. **Test photo** runs detection locally without starting a watch.

### Where to make changes

- `Sources/CouchWatch` contains visit tracking, session history and timeline calculations.
- In `Sources/CouchWatchApp`, `Monitor` coordinates a watch. `SessionAudio` handles sound episodes, `AreaLayoutStore` saves camera layouts and `VisitObservation` turns detection results into Mac and iPhone status updates. `DetectionSchedule` times recognition, `DogFollower` follows a selected dog between checks and `VisitPresence` verifies visual evidence against a confirmed sighting.
- `Remote` manages the connection, pairing and live stream. `DashboardActions` handles authenticated commands, `DashboardContent` produces status and media responses, and `DashboardAssets` serves the same web files in the app and developer preview.
- In `Resources/Web`, `app.js` connects the dashboard to the Mac. `activity.js`, `player.js` and `alerts.js` manage history, playback and notifications. `talk.js` uses MediaRecorder for voice and video. It decodes voice offline on release and sends video as H.264/AAC MP4 (up to 4 MiB). When adding a dashboard script, include it in `index.html`, `DashboardAssets.scripts` and `scripts/build-app`.

### Package a release

Run `scripts/package-release --test` on any development Mac to build both architectures and exercise packaging, signing and verification with a temporary key. It discards the test artifacts. For real releases, Sparkle uses the login Keychain account `local.dogcam.CouchWatch`. Allow Sparkle’s tools to access the signing key when prompted. Keep a secure backup of that key following [Sparkle’s key management instructions](https://sparkle-project.org/documentation/#eddsa-ed25519-signatures). Losing the private key can require another manual installation. Never commit it or upload it with a release.

1. For a new version, run `scripts/bump-version` for the next patch or `scripts/bump-version 0.3.0` for a specific higher version. Both increment the numeric build in `Resources/Info.plist`. Skip this step if the version is already prepared.
2. Commit and push the release changes to `main`. Sign in with the GitHub CLI on the signing Mac.
3. Run `scripts/package-release --publish`. It checks that the working tree is clean, HEAD matches GitHub main and both versions increased. It runs the Swift and dashboard tests, builds and verifies the universal ZIP, signs the update and feed, and creates the GitHub tag and latest release with all three assets. Release notes default to commit subjects since the last release. Use `--notes path/to/notes.txt` to supply your own text for both GitHub and Sparkle.

Omit `--publish` to prepare signed files in `dist/` locally. For manual publication, attach the universal ZIP, its SHA-256 checksum and the unmodified `appcast.xml` to the matching `vX.Y.Z` release before marking it latest. The app reads [the latest feed](https://github.com/madamyk/CouchWatch/releases/latest/download/appcast.xml). A release without that asset breaks update checks.
