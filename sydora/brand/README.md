# Sydora brand: Kinetic

The mark is an asymmetrical ribbon with a central aperture, in burgundy
`#3A0007`, aqua `#7DD6D9` and citron `#D9DC3A` (all colors and the type
notes: [`tokens.json`](tokens.json)). Keep its shape and colors; don't
replace it with a letter, a browser window or code brackets.

| File | Use |
|---|---|
| `svg/sydora-symbol-kinetic.svg` | The mark |
| `svg/sydora-symbol-flat.svg`, `-mono-burgundy`, `-mono-ivory`, `-outline` | Flat, one-color and line versions, for small sizes and single-color print |
| `svg/sydora-browser-light.svg` / `-dark.svg` | Mark and wordmark for light / dark surfaces (`-tagline` adds "Open source developer browser", `-mono` is one color) |
| `icons/svg/<theme>.svg` | The six app icon themes on Apple's 1024 grid: Kinetic, Ivory, Aqua, Citron, Outline, Prism |
| `icons/png/<theme>/<px>.png` | Their renders at 16–1024 px, the inputs of `scripts/make-icons.sh` |
| `icons/manifest.json` | Theme ids, sources and where each icon goes in the app |

The SVGs are the masters: real paths, no embedded images or fonts (the
wordmark's letters are outlined; the app keeps the system font). They are
a careful vector reconstruction of the approved raster artwork, so they
are smooth where the original had a fine surface grain.

## In the app

`scripts/make-icons.sh` builds, from `icons/png`, the app's own icon
(`App/Resources/AppIcon.icns`, Kinetic, what Finder shows), one `.icns`
per other theme (`App/Resources/AppIcons/`, up to 512 px, for the Dock),
the mark layer the "Space color" icon draws on its tile, and the web icons.
The app draws nothing from SVG at run time. Its icon choice, the
space-colored icon and the daily theme are in
`App/Sources/OpenArch/Model/AppIcons.swift`; the Dock keeps the choice
while the app is closed through `App/Sources/OpenArchDockTile`, and the
signed bundle is never changed.

Change an icon: edit its SVG, render the PNGs (e.g. `rsvg-convert -w 512
icons/svg/aqua.svg -o icons/png/aqua/512.png` for each size), run
`scripts/make-icons.sh`, rebuild.
