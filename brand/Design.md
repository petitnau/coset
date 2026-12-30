# Coset’s mark

The left coset of a subgroup *H* by an element *a* is *aH* = { *ah* | *h* ∈ *H* }. In the [monogram](Monogram.svg), the curve of the italic *a* forms the crossbar of *H*.

| Stable releases | Nightly, development builds and release candidates |
| --- | --- |
| ![Cobalt](Icon-128.png) | ![Graphite](IconPreview-128.png) |

On Mac the [build](../scripts/app_icon.py) selects Cobalt only for the regular app without a prerelease suffix or a `CosetCandidate` key. A release candidate shares the stable app’s bundle identifier. Ubuntu and Windows [select the artwork](Icons.cmake) from the build suffix. The Windows installer uses the verified version of the executable. Changing channels requires no manual icon swap.

## Editing the icons

Normal builds use the checked-in assets. Open the `.icon` documents in Icon Composer to edit them. Each design has a companion `Small.icon` document with heavier strokes and more space between the letters for 16- and 32-pixel images.

To regenerate the files, run these commands from the editor repository on a Mac with Xcode 26 and Icon Composer. Set `ICTOOL` if the executable is outside the default Xcode location.

```sh
swift scripts/icon.swift brand/Coset.icon .build/Art
swift scripts/icon.swift brand/CosetPreview.icon .build/Art
cp .build/Art/Coset.icns .build/Art/Coset.ico .build/Art/Icon-128.png brand/
cp .build/Art/CosetPreview.icns .build/Art/CosetPreview.ico .build/Art/IconPreview-128.png brand/
cp brand/Icon-128.png site/icon.png
cp brand/IconPreview-128.png site/preview.png
python3 -B tests/icons.py
```

Check the small sizes on both light and dark backgrounds before committing the source and exports together.
