# tools

| 脚本 | 用途 |
|---|---|
| `gen_ima_reference.py` | 用一个独立的标准 IMA-ADPCM 解码器，生成单元测试的参考数据 `Tests/RingCoreTests/Fixtures/ima-reference.json`（输入是程序合成的，不含任何录音） |
| `redecode.py` | 把 `ringmic` 抓包目录（`captures/<时间>/`）里的 `payload.bin` 按每段推流、按实测采样率重新解码成 WAV，一个样本都不丢。需要 numpy |
| `make-driver-icon.swift` | 把 `design/driver-icon/ChipletRing.svg` 渲染成驱动图标 `driver/ChipletRing.icns`（在仓库根目录运行 `swift tools/make-driver-icon.swift`，需要 macOS 14+） |

抓包目录里可能有你说话的声音，不要提交到公开仓库（`captures/` 已经在 `.gitignore` 里）。
