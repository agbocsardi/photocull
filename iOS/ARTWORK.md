# Mobile artwork

All custom illustration sources are SVGs. The app uses native SF Symbols for controls. Xcode compiles the SVGs in [Assets.xcassets](App/Assets.xcassets) with vector data preserved.

- [Coast](App/Assets.xcassets/Coast.imageset/Coast.svg) and [Dusk](App/Assets.xcassets/Dusk.imageset/Dusk.svg) are the daytime and evening scenes.
- The six practice frames use independent view boxes. The aspect ratios range from the portrait [Village](App/Assets.xcassets/Village.imageset/Village.svg) to the panoramic [Afterglow](App/Assets.xcassets/Afterglow.imageset/Afterglow.svg). To change their order or captions, edit `Frame.samples` in [Rounds.swift](App/Rounds.swift).
- [Iris.svg](App/AppIcon.icon/Assets/Iris.svg) adapts the repository’s [Pinwheel Harvest](../icon/icon-a.svg). The [Icon Composer file](App/AppIcon.icon/icon.json) supplies the background and scale. Xcode builds the system icon sizes from that vector source.

No network request or Photos permission is needed for the artwork or practice rounds.
