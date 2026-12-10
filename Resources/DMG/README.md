# DMG window

`./make.sh dmg` copies these into the disk image so Finder opens it with the
install instructions and the icons in place.

- `background.html`: the artwork. Render it at 600×380 at 1x and 2x, then
  `tiffutil -cathidpicheck bg.png bg@2x.png -out background.tiff`.
- `DS_Store`: the Finder layout (window size, icon size and positions,
  background). Made with [dmgbuild](https://github.com/dmgbuild/dmgbuild) for a
  volume named `Mool` with `Mool.app` at (165, 166) and `Applications` at
  (435, 166) in a 600×408 window. Regenerate it if the layout changes. It finds
  the background by volume name, so the volume must stay named `Mool`.
