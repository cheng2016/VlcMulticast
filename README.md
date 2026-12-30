# VLC 双路 UDP 组播推流

用本机已安装的 VLC，把两路 MPEG-TS 文件推到局域网组播地址。本仓库**不内置** VLC，Windows / macOS 均可。

## 需要什么

1. **Windows 10/11** 或 **macOS**
2. 已安装 [VLC](https://www.videolan.org/vlc/)
3. 两路 `.ts` 素材（绝对路径）
4. 发送端尽量**有线**，与接收端同一二层网段
5. macOS 需有 `python3`（系统自带或 Homebrew）

## 目录说明

| 文件 | 平台 | 作用 |
|------|------|------|
| `config.json` | 共用 | 配置 VLC 路径、素材、组播地址 |
| `vlc-multicast.cmd` | Windows | 启动控制器菜单 |
| `vlc-multicast.ps1` | Windows | 控制器 |
| `udp-relay.ps1` | Windows | 组播中继 |
| `vlc-multicast.sh` | macOS | 控制器菜单 |
| `udp-relay.py` | macOS | 组播中继 |
| `tools/mc-probe.ps1` | Windows | 收 8 秒对包 |
| `tools/mc-probe.py` | macOS | 收 8 秒对包 |
| `state.json` / `logs/` | 共用 | 运行状态与日志（勿手改 state） |

## 配置

编辑 `config.json`：

```json
{
  "schemaVersion": 1,
  "vlcPath": "",
  "ttl": 1,
  "networkConfirmed": true,
  "streams": [
    {
      "id": 1,
      "name": "频道1",
      "file": "/Users/you/videos/4K.ts",
      "group": "239.10.10.1",
      "port": 5000
    },
    {
      "id": 2,
      "name": "频道2",
      "file": "/Users/you/videos/HD.ts",
      "group": "239.10.10.2",
      "port": 5000
    }
  ]
}
```

### `vlcPath` 示例

| 系统 | 示例 |
|------|------|
| Windows | `C:\\Program Files\\VideoLAN\\VLC\\vlc.exe` |
| macOS App | `/Applications/VLC.app/Contents/MacOS/VLC` |
| Homebrew | `/opt/homebrew/bin/vlc` |

留空时会尝试自动探测上述常见位置。

其他字段：

- `file`：每路 TS 绝对路径（Windows 用 `\\`，macOS 用 `/`）
- `group` / `port`：组播地址与 UDP 端口
- `ttl`：默认 `1`
- `networkConfirmed`：确认组地址可用后设为 `true`

## Windows 使用

1. 填好 `config.json`
2. 双击 `vlc-multicast.cmd`
3. 选 `1` 启动全部
4. 确认出口显示 **`[有线]`**，并有每 5 秒速率

本机自测：

```text
"C:\Program Files\VideoLAN\VLC\vlc.exe" --miface-addr=你的有线IP udp://@239.10.10.2:5000
```

## macOS 使用

```bash
chmod +x vlc-multicast.sh udp-relay.py tools/mc-probe.py
# 编辑 config.json：vlcPath + 两路 file
./vlc-multicast.sh
```

或无参数直接启停：

```bash
./vlc-multicast.sh Validate
./vlc-multicast.sh StartAll
./vlc-multicast.sh Status
./vlc-multicast.sh StopAll
```

本机自测（指定网卡 IP）：

```bash
/Applications/VLC.app/Contents/MacOS/VLC --miface-addr=你的有线IP udp://@239.10.10.2:5000
```

对包（另一台同网段机器）：

```bash
python3 tools/mc-probe.py --group 239.10.10.2 --port 5000 --interface-ip 本机有线IP --seconds 8
```

## 接收地址

- 频道1：`udp://@239.10.10.1:5000`
- 频道2：`udp://@239.10.10.2:5000`

## 排查要点

- 插拔网线或换网段后，必须**停止再启动**。
- 发送日志正常、本机无画面：多半加组加错网卡，加 `--miface-addr=有线IP`。
- 详细发送看 `logs/controller.log`、`logs/relay-5600x.log`。
- 组播对 WiFi 不友好；电视/接收端尽量有线。

## 说明

- 不转码；按文件原始码率泵 UDP。
- 先发到本机 `127.0.0.1:5600x`，再由中继强制从所选网卡发出组播。
- 不修改系统路由/防火墙。
- 循环到片尾不保证无缝。
