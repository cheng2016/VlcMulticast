# VLC 双路 UDP 组播推流

用本机已安装的 VLC，把两路 MPEG-TS 文件推到局域网组播地址。本目录**不再内置** VLC 播放器。

## 需要什么

1. Windows 10/11
2. 已安装 [VLC](https://www.videolan.org/vlc/)（64 位即可）
3. 两路 `.ts` 素材文件
4. 发送端尽量走**有线**网卡，与接收端同一二层网段

## 目录说明

| 文件 | 作用 |
|------|------|
| `config.json` | 配置本机 `vlc.exe`、素材路径、组播地址 |
| `vlc-multicast.cmd` | 双击启动控制器菜单 |
| `vlc-multicast.ps1` | 控制器（启停、选网卡、状态） |
| `udp-relay.ps1` | 本机中继：强制从指定网卡发出组播 |
| `state.json` | 运行状态（勿手改） |
| `logs/` | 控制器与中继日志 |
| `tools/mc-probe.ps1` | 可选：本机/另一台电脑收 8 秒对包 |

## 配置

编辑 `config.json`：

```json
{
  "schemaVersion": 1,
  "vlcPath": "C:\\Program Files\\VideoLAN\\VLC\\vlc.exe",
  "ttl": 1,
  "networkConfirmed": true,
  "streams": [
    {
      "id": 1,
      "name": "频道1",
      "file": "D:\\videos\\4K.ts",
      "group": "239.10.10.1",
      "port": 5000
    },
    {
      "id": 2,
      "name": "频道2",
      "file": "D:\\videos\\HD.ts",
      "group": "239.10.10.2",
      "port": 5000
    }
  ]
}
```

关键字段：

- `vlcPath`：本机 `vlc.exe` 完整路径。留空时会尝试自动探测常见安装位置。
- `file`：每路 TS 素材的绝对路径。
- `group` / `port`：组播地址与 UDP 端口。
- `ttl`：默认 `1`（同一链路；跨路由需网络侧配合）。
- `networkConfirmed`：确认组地址可用后再设为 `true`。

也可启动后菜单选 **C** 交互填写。

## 使用

1. 填好 `config.json`
2. 双击 `vlc-multicast.cmd`
3. 选 **1** 启动全部（或 3/5 启动单路）
4. 看控制台是否显示出口为 **`[有线]`**，以及每 5 秒发送速率
5. 选 **2** 停止全部；关闭窗口也会停止本工具启动的推流

接收地址示例：

- 频道1：`udp://@239.10.10.1:5000`
- 频道2：`udp://@239.10.10.2:5000`

本机另开 VLC 自测时，建议指定有线网卡 IP，避免加到 Wi-Fi Direct 虚拟网卡：

```text
"C:\Program Files\VideoLAN\VLC\vlc.exe" --miface-addr=你的有线IP udp://@239.10.10.2:5000
```

## 排查要点

- 插拔网线或换网段后，必须**停止再启动**，才会重新选出口。
- 发送日志正常、本机 VLC 无画面：多半是本机加组加错网卡（见上）。
- 电视有线能播、笔记本不能：在笔记本有线 IP 上跑 `tools\mc-probe.ps1` 对包。
- 详细发送情况看 `logs\controller.log`、`logs\relay-5600x.log`。

## 说明

- 不转码；按文件原始码率泵 UDP。
- 不修改系统路由/防火墙策略。
- 循环播放到片尾不保证无缝。
- Android 可用官方 VLC 客户端打开同样的 `udp://@组地址:端口`（WiFi 收组播不稳定）。
