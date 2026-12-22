# 菜单栏图标

本项目原创的“切面智环”图标，SVG 源文件在 `design/menubar-icons/svg/`。这里是导出的 18×18 pt 矢量 PDF，`scripts/build-app.sh` 会把它们拷进 App 包的 `Contents/Resources/`，App 按文件名加载。

| 状态 | 文件 | 模板图 |
|---|---|---|
| 没连上（找戒指、重连中、省电断开） | `ring-disconnected.pdf` | 是 |
| 待机 | `ring-idle.pdf` | 是 |
| 收音中 | `ring-recording.pdf` | **否**（橙色 #FF7A00） |
| 暂停 | `ring-paused.pdf` | 是 |
| 需要处理（缺权限、蓝牙关了） | `ring-attention.pdf` | 是 |
| 待机且电量 ≤ 20% | `ring-low-battery.pdf` | 是（收音时仍显示收音图标） |
| 正在替你按住快捷键 | `ring-holding.pdf`（还没有，暂时显示收音图标） | 建议用模板图 |

模板图是黑色加透明背景，系统会自动适配深色和浅色菜单栏。
