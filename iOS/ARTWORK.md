# Mobile artwork

All custom illustration sources are SVGs. The app uses native SF Symbols for controls. The coast, practice frames, and bullfinch use vector assets in [Assets.xcassets](App/Assets.xcassets).

- [Picnick.swift](../Sources/PhotoCullApp/Picnick.swift) shares the aperture and bilberry perch with macOS. The [folded aperture](../pwa/icons/aperture.svg), [bilberry](../pwa/icons/bilberry.svg) and [bullfinch](../pwa/icons/bullfinch.svg) come from the studio drawings. Keep the iOS bullfinch SVG in sync with its web source. The iOS aperture and bilberry use the same PNG exports as the Mac and web clients.
- [Coast](App/Assets.xcassets/Coast.imageset/Coast.svg) and [Dusk](App/Assets.xcassets/Dusk.imageset/Dusk.svg) are the daytime and evening scenes.
- The six practice frames use independent view boxes. The aspect ratios range from the portrait [Village](App/Assets.xcassets/Village.imageset/Village.svg) to the panoramic [Afterglow](App/Assets.xcassets/Afterglow.imageset/Afterglow.svg). To change their order or captions, edit `Frame.samples` in [Rounds.swift](App/Rounds.swift).
- [Iris.svg](App/AppIcon.icon/Assets/Iris.svg) adapts the repository’s [Pinwheel Harvest](../icon/icon-a.svg). The [Icon Composer file](App/AppIcon.icon/icon.json) supplies the background and scale. Xcode builds the system icon sizes from that vector source.

No network request or Photos permission is needed for the artwork or practice rounds.
