# Third-party notices

`vRemoter` contains code adapted from
[fanxeon/mi-ao](https://github.com/fanxeon/mi-ao), distributed under the MIT
License, Copyright (c) 2026 FanXeon@Poemcoder with Codex.

Its ATVV protocol and IMA/DVI ADPCM implementation were informed by:

- [b0o/ATVVoice](https://github.com/b0o/ATVVoice), MIT License,
  Copyright (c) 2026 Maddison Cohodas.
- [Google Voice over BLE specification v1.0](https://wangefan.github.io/linux_kernel_driver/resources/Google_Voice_over_BLE_spec_v1.0.pdf).

`vRemoteDriver.driver` is a modified build of
[ExistentialAudio/BlackHole](https://github.com/ExistentialAudio/BlackHole)
and remains licensed under GNU GPL v3. Earlier builds used 0.4.1. The local
[driver builder](Driver/README.md) has been tested with 0.7.1 and preserves
the upstream bundle version. [The patch script](Driver/prepare-driver.py)
documents the binary-level modifications. BlackHole's original license is
preserved inside the generated driver bundle.
