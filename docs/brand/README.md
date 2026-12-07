# Brand

## App icon: origami pigeon

`origami-pigeon/` is the current icon: a white origami pigeon with a pink
wing on near-black. The SVGs are the sources; every PNG in the apps and on
the site is rendered from them at 1024 px and scaled down.

| Source | Used for |
| --- | --- |
| `icon.svg` | Full-bleed 1024 square, since iOS rounds the corners itself: `ios-app/…/AppIcon.appiconset/AppIcon.png` (no alpha channel) and `site/apple-touch-icon.png` (180 px) |
| `icon-macos.svg` | Apple's macOS grid, an 824 px tile with 185.4 px corners and a shadow on a transparent 1024 canvas: `macos-app/…/AppIcon.appiconset` (16 to 1024 px) |
| `icon-tile.svg` | Full-size rounded tile, rounded like the site's CSS rounds it: `site/favicon.svg` (a copy) and `site/favicon-32.png` |

## Previous icon: waving figure

`waving-figure/` keeps the icon used before the origami pigeon, for reuse
elsewhere:

- `icon.svg`: the source (it was `site/favicon.svg`; the retired Tauri app
  still has its own copy and exports in `desktop-app/src-tauri/icons/`)
- `ios/AppIcon.appiconset` and `macos/AppIcon.appiconset`: asset catalog
  sets that drop straight into an Xcode project
- `web/`: the site's `favicon-32.png` and `apple-touch-icon.png`
