# PhotoCull for iPhone and iPad

Open [PhotoCull.xcodeproj](PhotoCull.xcodeproj) in Xcode 26 or newer, choose the **PhotoCull** scheme and an iOS 17 or newer simulator, and run. The project is checked in. The iOS app uses Apple frameworks and shares [API v2 data types](../Sources/PhotoCullServer/DTO.swift) directly with the host. It does not build the Mac app or require Rust.

For a physical device, choose your development team under Signing & Capabilities and use a bundle identifier available to that team. This checkout includes no signing identity or provisioning profile.

## A first round

**Try a practice round** uses six bundled SVG illustrations of different shapes. No account, server, or Photos permission is needed.

- Start with 5, 10 or 20 photos. Custom rounds also offer 40. The progress bar covers only this round.
- Swipe right to keep or left to set aside. The buttons work too. Use **Later** when you’re unsure. Undo works back through the round, including on the finish screen.
- Double-tap to zoom, pinch to fine-tune and drag to pan. Tap the split rectangle to compare with the next photo once its preview arrives. Zoom and pan move both photos together. Close Compare to return to the same decision.
- Stop with the close button whenever you like. Each decision is saved as you go. Starting a new round chooses from what’s still unseen.

## Editing

The stage, comparison view and review grids fit each image to its own proportions. Tap **Rotate** for a clockwise quarter turn. **Crop & tilt** opens a full-screen editor. Drag a corner or edge to resize the crop, or drag inside to reposition it. Select **Free**, **Original**, **1:1**, **4:3**, **3:2** or **16:9**. The angle slider and step buttons cover ±45° in 0.25° increments. Tap the angle to zero the tilt. **Reset** clears all adjustments in the draft. **Apply** saves and **Cancel** discards the draft.

After an edit, the ellipsis menu can show the original or clear the edits. Practice edits last for that round. For Apple Photos, adjustments stay in PhotoCull on this device. Album actions add the existing assets. Use **Save edited copy** in the ellipsis menu to create a separate JPEG still in Photos. This leaves the original and any Live Photo motion or RAW data intact.

## Apple Photos

Grant selected or full access. **Choose more photos** reopens the picker for limited access. Review uses still images, including the still frame of a Live Photo. Photos may download an iCloud preview. This app never sends Apple Photos assets to a PhotoCull server.

**One random day** samples a calendar day from the matching photos. **Time capsule** finds the current month in past years. **Close together** finds shots within five seconds of a neighbor. These are capture-time groups, with no visual similarity analysis. Themes appear when there are matches. **Custom round** combines album, date, photo type, shape, location presence, favorites, decision and ordering.

**Keep** records a choice on this device. Open **Keepers** to add selected picks to a new or editable Photos album. **Later** saves a separate group for another round. **Set aside** records a reversible choice. In either review grid, **Put back** clears the app’s mark. It doesn’t remove album membership.

Deleting requires a selection in **Set aside**, explicit confirmation, and a Photos change request. Deletion affects iCloud Photos where enabled. Favorites, burst representatives and read-only assets are protected from deletion. App decisions are stored as local identifiers and marks in the app container, separately from Photos. Removing the app removes its local review history.

## PhotoCull server

Open the gear on the welcome screen and select **Connect to server**. Turn on **Show server on home screen** for a permanent shortcut. Hiding it preserves pairing and sync.

Enable **Cull from phone** on the Mac or use a [home server](../docs/HOME-SERVER.md). Make sure the phone can reach that host, including joining its tailnet if needed. Paste the complete HTTPS pairing link ending in `#token=…` into **Connect to server**. Keep the link private. The app stores it in the device Keychain. Use the gear in Sessions to update a link or unpair.

Session routes use opaque IDs. Review by filename, camera, RAW availability, edits, orientation or decision. Some filters depend on EXIF information supplied by the host. **Skip** leaves the existing server decision alone. **Rotate** and **Crop & tilt** edit a server preview. Only changed fields are submitted. The app displays recovering or finalizing sessions as read-only.

Pending edits survive restarts. The app retries in the foreground and polls the open session every five seconds. Viewing the session list and loading uncached previews require a connection. Check sync status before finalizing elsewhere. Unpairing with pending edits requires explicitly discarding them.

A home server advertising Finalize can archive an entirely decided, synced session after confirmation. The app re-reads the reviewed session and sends its revision with the request. An intervening change requires a new review. The embedded Mac host leaves Finalize to the Mac.

## Development

Run the tests with Product → Test in Xcode, or substitute an available iOS simulator name in this command from the repo root.

```sh
xcodebuild -project iOS/PhotoCull.xcodeproj -scheme PhotoCull \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' test
```

The test target exercises selection, calendar boundaries, undo, bundled assets, preview geometry, outbox coalescing, and HTTP behavior using an in-memory URL protocol. Use synthetic sessions and simulator photos for manual checks. Never pair a development run with a real library.

If adding files or editing build settings, update [project.yml](project.yml) and regenerate with `cd iOS && xcodegen generate`. Commit the generated Xcode project with the change. See [artwork notes](ARTWORK.md) for asset provenance.
