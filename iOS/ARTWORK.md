# Mobile artwork

All custom illustration sources are SVGs. The app uses native SF Symbols for controls. The clearing scenes and practice frames use vector assets in [Assets.xcassets](App/Assets.xcassets).

- [Picnick.swift](../Sources/PhotoCullApp/Picnick.swift) shares the aperture and session-progress edelweiss bloom with macOS. The [folded aperture](../pwa/icons/aperture.svg), [bilberry](../pwa/icons/bilberry.svg), and layered edelweiss (`edelweiss-stem`, `edelweiss-buds`, `edelweiss-crown`) come from the studio drawings and use the same PNG exports across Mac, iOS, and web.
- [Clearing](App/Assets.xcassets/Clearing.imageset/Clearing.svg) and [LastLight](App/Assets.xcassets/LastLight.imageset/LastLight.svg) are the daytime and dusk Carpathian clearing scenes.
- The six practice frames use independent view boxes. The aspect ratios range from the portrait [Village](App/Assets.xcassets/Village.imageset/Village.svg) to the panoramic [Afterglow](App/Assets.xcassets/Afterglow.imageset/Afterglow.svg). To change their order or captions, edit `Frame.samples` in [Rounds.swift](App/Rounds.swift).
- [Iris.svg](App/AppIcon.icon/Assets/Iris.svg) adapts the repository’s [Pinwheel Harvest](../icon/icon-a.svg). The [Icon Composer file](App/AppIcon.icon/icon.json) supplies the background and scale. Xcode builds the system icon sizes from that vector source.

No network request or Photos permission is needed for the artwork or practice rounds.
