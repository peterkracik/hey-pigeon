# Brand

## App icon: origami pigeon

`origami-pigeon/` is the current icon: a white origami pigeon with a pink
wing on near-black. The SVGs are the sources; every PNG in the apps and on
the site is rendered from them at 1024 px and scaled down.

| Source | Used for |
| --- | --- |
| `icon.svg` | Full-bleed 1024 square, since iOS rounds the corners itself: `ios-app/…/AppIcon.appiconset/AppIcon.png` (no alpha channel) and `site/apple-touch-icon.png` (180 px) |
| `icon-macos.svg` | Apple's macOS grid, an 824 px tile with 185.4 px corners and a shadow on a transparent 1024 canvas: `macos-app/…/AppIcon.appiconset` (16 to 1024 px) |
| `icon-tile.svg` | Full-size rounded tile, rounded like the site's CSS rounds it: `site/favicon.svg` (a copy), `site/favicon-32.png`, and the retired Tauri app's `desktop-app/src-tauri/icons/icon-source.svg` (a copy) with its PNGs and `icon.ico` |
| `pigeon.svg` | The bird alone with its floor, no ground, cropped to it, for a page in the icon's night: `site/pigeon.svg` (a copy), at the foot of heypigeon.app |

The Tauri app's `icon.icns` is rendered from `icon-macos.svg`, as the Mac
app's set is.

The icon's ground is a radial gradient from `#1D1F2F` to `#0A0B11`, and the
ink is `#0B0D12`, the apps' `textPrimary`. The wing is a gradient either side
of the apps' `accent` pink `#EE4D9B` (`#F55FA7` to `#E5418C`): the one pink,
as an unread row's corner is.

## Previous icon: waving figure

`waving-figure/` keeps the icon used before the origami pigeon, for reuse
elsewhere:

- `icon.svg`: the source (it was `site/favicon.svg` and the retired Tauri
  app's `icon-source.svg`)
- `ios/AppIcon.appiconset` and `macos/AppIcon.appiconset`: asset catalog
  sets that drop straight into an Xcode project
- `web/`: the site's `favicon-32.png` and `apple-touch-icon.png`
