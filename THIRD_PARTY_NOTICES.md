# Third-Party Notices

This repository includes or optionally integrates with the following third-party open-source components:

## Vendored Browser Modules (`packs/_vendor/`)

- **Three.js** (`three.module.min.js`, `GLTFLoader.js`, `FBXLoader.js`, `BVHLoader.js`, `BufferGeometryUtils.js`, `NURBSCurve.js`, `NURBSUtils.js`)
  - Copyright (c) 2010-2024 Three.js Authors
  - License: MIT (`https://github.com/mrdoob/three.js/blob/dev/LICENSE`)
- **@pixiv/three-vrm** (`three-vrm.module.min.js`, `three-vrm-animation.module.min.js`)
  - Copyright (c) 2019-2024 pixiv Inc.
  - License: MIT (`https://github.com/pixiv/three-vrm/blob/release/LICENSE`)
- **fflate** (`fflate.module.js`)
  - Copyright (c) 2023 Arjun Barrett
  - License: MIT (`https://github.com/101arrowz/fflate/blob/master/LICENSE`)
- **PixiJS** (`pixi.min.js`)
  - Copyright (c) 2013-2017 Mathew Groves, 2017-2022 Englercj
  - License: MIT (`https://github.com/pixijs/pixijs/blob/dev/LICENSE`)
- **pixi-live2d-display** (`pixi-live2d-cubism4.min.js`)
  - License: MIT (`https://github.com/guansss/pixi-live2d-display/blob/master/LICENSE`)

## Embedded Reference Data (`daemon/internal/control/`)

- **CJK Pinyin Lookup Table** (`daemon/internal/control/pinyin_table.txt`)
  - Toneless Mandarin pinyin lookup table covering CJK Unified Ideographs (`U+4E00`–`U+9FFF`, 20,992 code points), generated offline via Unicode/ICU (`Han-Latin` transliteration) and supplemented with common Mandarin surname polyphone readings in `pinyin.go`.
  - Unicode / ICU Data License: Unicode License v3 (`https://www.unicode.org/license.txt`)

## Optional External Tools & Proprietary Components (Not Bundled)

- **Peekaboo CLI** (`openclaw/tap/peekaboo`) is an optional external macOS accessibility/screen automation CLI invoked only when the user explicitly installs it and enables the experimental Peekaboo toggle in Settings. It is not bundled in this repository and remains subject to its upstream license.
- **Live2D Cubism Core** (`packs/_vendor/live2dcubismcore.min.js`) is proprietary software licensed by Live2D Inc. and is intentionally excluded from this repository. If you import a Live2D Cubism 4 model pack, download the official Cubism SDK for Web from Live2D Inc. and place `live2dcubismcore.min.js` into `packs/_vendor/`.
