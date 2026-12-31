# 第十六阶段 · A2540 免诊断收音验证

## 本机结论

2026-12-28，macOS 27.3.1，A2540，BLE 004C:0314。以普通用户身份运行，全程没有安装蓝牙诊断描述文件、重启、运行 PacketLogger、调用蓝牙诊断服务、加载驱动或使用管理员授权。只给独立的 A2540-Link 申请了系统蓝牙权限。

**本机已配对状态下，四次按住 Siri 侧键都能识别，未取得任何可解码音频帧。** 该结论限于下面的接口和系统版本。[第十五阶段](Hold.md) 使用诊断路径取得过两段可听语音，这次未复用那条路径。没有依赖 SayAll Plus、从 Mac 麦克风取音或接入虚拟麦克风。

### Core Bluetooth 服务检查

用管理和音频接口核对同一物理来源，使用其 UUID 查询外设。只在匹配同一 UUID 且 HID 仍在线时，才建立独立应用的本地连接。没有依靠名称猜测或连接其他设备。检查普通应用可见的服务后，释放本程序的连接。

| 项目 | 本机结果 |
| --- | --- |
| 按 UUID 查找 | 成功，名称和 UUID 也与已连接设备匹配 |
| 查询已连接设备的 180A 和 180F 服务 | 设备信息、电池两项均匹配 |
| 查询已连接设备的 1812 服务 | 未匹配 A2540 |
| 建立本地连接后发现所有可见服务 | 共 2 项，未发现 1812 或 128 位自定义服务 |
| HID Report 和 Report Reference | 未进入特征、描述符查询阶段，未订阅通知 |

[Apple 外设查找](https://developer.apple.com/documentation/corebluetooth/cbcentralmanager/retrieveperipherals%28withidentifiers%3A%29)、[服务发现](https://developer.apple.com/documentation/corebluetooth/cbperipheral/discoverservices%28_%3A%29)和 [Bluetooth SIG 编号表](https://www.bluetooth.com/wp-content/uploads/Files/Specification/HTML/Assigned_Numbers/out/en/index-en.html)说明了所用接口与编号。其他平台的线缆或空口报告编号不能直接当成本机的公开 HID 报告 ID。只查 1812 会漏掉实际已连接的遥控器。

### HID 收音实测

对照组共享打开接口 0 和 5。分别使用 IOHID 原始报告、IOHIDQueue、Core HID 输入报告和 Core HID 元素更新。第二组另以接口 2 唯一的 Siri 元素作为输入对照，并在按下后约 250 毫秒主动请求接口 5 声明的 0xFF 输入报告，单次等待上限 120 毫秒。两次请求均未取得数据。

| 组别 | 按住时长 | 按下至发开麦请求 | IF0 和 IF5 被动输入 | 主动读取 | 关麦请求 |
| --- | ---: | ---: | --- | --- | --- |
| 共享监听 1 | 1.564 秒 | 0.5 ms | 全部为 0 | 未请求 | 成功 |
| 共享监听 2 | 2.565 秒 | 0.6 ms | 全部为 0 | 未请求 | 成功 |
| 主动读取 1 | 2.325 秒 | 0.9 ms | 全部为 0 | unavailable | 成功 |
| 主动读取 2 | 2.434 秒 | 0.9 ms | 全部为 0 | unavailable | 成功 |

四次开麦请求均成功返回，松开到发关麦请求约 0.1 ms。第二组用户确认主动按了两次，Core HID 独立收到 4 次侧键变化。没有音频进入解码器，无法通过调整解码、降噪或音量解决。请求成功只说明接口接受了请求，不能证明本轮遥控器已实际发送音频。主动读取的旧版计数只保留了通用失败类别，不能将其解释为某个具体权限错误。实测后已细化错误分类和结果栏显示，未重复开麦。

[Apple Core HID 输入通知](https://developer.apple.com/documentation/corehid/communicatingwithhiddevices)和[主动读取接口](https://developer.apple.com/documentation/corehid/hiddeviceclient/dispatchgetreportrequest%28type%3Aid%3Atimeout%3A%29)用于两组对照。共享监听无数据与 [SiriRemoteForge 的第三代实验](https://github.com/HOLODATA-COM/SiriRemoteForge/blob/main/docs/mic-reverse-engineering.md)有相似之处，本机能通过 UUID 找到外设。第三代的实验不能替代 A2540 的真机结果。

## 独立工具

- [Daily-Link.command](Daily-Link.command) 启动 A2540-Link，点击「检查蓝牙接口」后查询已连接的设备。只读元数据，不扫描、配对、订阅或读写特征值。系统蓝牙授权由用户决定。无需此工具时可在「系统设置 → 隐私与安全性 → 蓝牙」单独关闭 A2540-Link 的授权。
- [Daily-HID.command](Daily-HID.command) 在 macOS 15 及以上启动 A2540-Daily。新版本默认采用第二组方案。点击「准备侧键」，绿色就绪后按住 Siri 键，每次最多 4 秒，最多两次。当前版本直接读取仅在首个结果符合语音格式并持续更新时才继续，空结果、失败或重复即停。仅接受同一来源连续三帧，避免不同监听方式重复计数。松开、Esc、失焦、断开、超时或已知映射冲突会结束当次收音或测试。无独占、不屏蔽按键，出现其他动作时请松手并停止。
- 录音如有只在本机内存中试听。启动脚本将状态和计数写入临时私有目录，不输出地址、设备名称、UUID、原始蓝牙报文或声音。测试结束后已核对两款工具退出、配置仍为空，原有管理、音频和侧键接口仍匹配。没有修改触控工具、按键映射或虚拟驱动。
- 离线检查使用 `Tools/A2540Mic/Daily-Link.command --test`、`Tools/A2540Mic/Daily-HID.command --test`。只校验监听准备状态可运行 `Tools/A2540Mic/Daily-HID.command --check`，不发送开关请求。

## 仍存在的限制

当前免费、实际听过人声的方案仍是限时 Apple 诊断。常驻诊断或一次安装高权限助手无法满足免诊断要求。例如 [iRemote](https://github.com/jono-shaw/iRemote) 说明其第一代方案依赖描述文件和提权助手，[TINKPA 的第三代项目](https://github.com/TINKPA/siri-remote-mic) 要求关闭系统完整性保护。本轮没有采用这些方案。后续若出现新的公开访问接口，可用这两个入口复测服务可见性和是否确实收到语音。保留现有配对与鼠标操作时，暂不建议把零帧通道接入正式应用。
