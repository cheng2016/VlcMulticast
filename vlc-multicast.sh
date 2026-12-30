#!/usr/bin/env bash
# VLC dual-channel MPEG-TS / UDP multicast controller for macOS.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
CONFIG_PATH="$ROOT/config.json"
STATE_PATH="$ROOT/state.json"
LOG_DIR="$ROOT/logs"
LOG_PATH="$LOG_DIR/controller.log"
RELAY_PY="$ROOT/udp-relay.py"
ACTION="${1:-Menu}"

mkdir -p "$LOG_DIR"

json_get() {
  # json_get <file> <python-expr-on-obj-named-d>
  local file="$1"
  local expr="$2"
  python3 - "$file" "$expr" <<'PY'
import json, sys
path, expr = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as f:
    d = json.load(f)
print(eval(expr, {"d": d}))
PY
}

json_write_state() {
  python3 - "$STATE_PATH" <<'PY'
import json, sys
path = sys.argv[1]
# stdin is JSON text
text = sys.stdin.read()
obj = json.loads(text)
with open(path, "w", encoding="utf-8") as f:
    json.dump(obj, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY
}

write_run_log() {
  local level="$1"
  local msg="$2"
  mkdir -p "$LOG_DIR"
  printf '%s %-5s %s\n' "$(date '+%Y-%m-%d %H:%M:%S.000')" "$level" "$msg" >>"$LOG_PATH"
}

ensure_state() {
  if [[ ! -f "$STATE_PATH" ]]; then
    printf '%s\n' '{"schemaVersion":1,"records":[]}' >"$STATE_PATH"
  fi
}

resolve_vlc() {
  local configured
  configured="$(json_get "$CONFIG_PATH" "d.get('vlcPath') or ''")"
  if [[ -n "$configured" && -x "$configured" ]]; then
    printf '%s\n' "$configured"
    return 0
  fi
  local c
  for c in \
    "/Applications/VLC.app/Contents/MacOS/VLC" \
    "/opt/homebrew/bin/vlc" \
    "/usr/local/bin/vlc"
  do
    if [[ -x "$c" ]]; then
      printf '%s\n' "$c"
      return 0
    fi
  done
  if command -v vlc >/dev/null 2>&1; then
    command -v vlc
    return 0
  fi
  return 1
}

check_config() {
  python3 - "$CONFIG_PATH" <<'PY'
import json, os, re, sys
path = sys.argv[1]
with open(path, encoding="utf-8") as f:
    d = json.load(f)
if d.get("schemaVersion") != 1:
    raise SystemExit("不支持此配置版本。")
if not d.get("networkConfirmed") is True:
    raise SystemExit("组地址尚未确认。请编辑 config.json 将 networkConfirmed 设为 true。")
streams = d.get("streams")
if not isinstance(streams, list) or len(streams) != 2:
    raise SystemExit("配置必须包含两路 streams。")
ids, groups = set(), set()
for s in streams:
    for k in ("id", "name", "file", "group", "port"):
        if k not in s:
            raise SystemExit(f"频道缺少字段：{k}")
    sid = int(s["id"])
    if sid not in (1, 2) or sid in ids:
        raise SystemExit("频道 ID 必须分别是 1、2。")
    ids.add(sid)
    file_path = s["file"]
    if not os.path.isabs(file_path):
        raise SystemExit(f"频道{sid}素材必须是绝对路径。")
    if not os.path.isfile(file_path):
        raise SystemExit(f"频道{sid}素材不存在：{file_path}")
    if not file_path.lower().endswith(".ts"):
        raise SystemExit(f"频道{sid}素材必须是 .ts 文件。")
    group = str(s["group"])
    if not re.match(r"^239\.\d{1,3}\.\d{1,3}\.\d{1,3}$", group):
        raise SystemExit("组地址必须为 239.x.x.x。")
    if group in groups:
        raise SystemExit("两路必须使用不同组地址。")
    groups.add(group)
    port = int(s["port"])
    if not (1 <= port <= 65535):
        raise SystemExit("UDP 端口无效。")
ttl = int(d.get("ttl", 1))
if not (1 <= ttl <= 255):
    raise SystemExit("TTL 无效。")
print("OK")
PY
}

hardware_kind_for_device() {
  local dev="$1"
  local info
  info="$(networksetup -listallhardwareports 2>/dev/null || true)"
  local port_name
  port_name="$(printf '%s\n' "$info" | awk -v d="$dev" '
    /^Hardware Port:/ { port=$0; sub(/^Hardware Port: /,"",port) }
    /^Device:/ && $2==d { print port; exit }
  ')"
  local lower
  lower="$(printf '%s' "$port_name" | tr '[:upper:]' '[:lower:]')"
  if [[ "$lower" == *wi-fi* || "$lower" == *wifi* || "$lower" == *airport* || "$lower" == *无线* ]]; then
    echo "无线|$port_name"
  elif [[ "$lower" == *ethernet* || "$lower" == *usb* || "$lower" == *thunderbolt* || "$lower" == *有线* || "$lower" == *lan* ]]; then
    echo "有线|$port_name"
  elif [[ -z "$port_name" ]]; then
    echo "未知|$dev"
  else
    echo "其他|$port_name"
  fi
}

choose_send_iface() {
  # Prefer default-route interface with a real IPv4.
  local def_if
  def_if="$(route -n get default 2>/dev/null | awk '/interface:/{print $2; exit}')"
  if [[ -z "$def_if" ]]; then
    write_run_log "ERROR" "没有找到默认路由网卡"
    return 1
  fi
  local ip
  ip="$(ipconfig getifaddr "$def_if" 2>/dev/null || true)"
  if [[ -z "$ip" ]]; then
    ip="$(ifconfig "$def_if" 2>/dev/null | awk '/inet /{print $2; exit}')"
  fi
  if [[ -z "$ip" || "$ip" == 127.* || "$ip" == 169.254.* ]]; then
    write_run_log "ERROR" "默认网卡 $def_if 没有可用 IPv4"
    return 1
  fi
  local kind_pair kind desc
  kind_pair="$(hardware_kind_for_device "$def_if")"
  kind="${kind_pair%%|*}"
  desc="${kind_pair#*|}"
  local gw
  gw="$(route -n get default 2>/dev/null | awk '/gateway:/{print $2; exit}')"
  write_run_log "INFO" "选中发送网卡 name=$def_if linkKind=$kind ip=$ip gateway=$gw desc=$desc"
  if [[ "$kind" == "无线" ]]; then
    echo "发送网卡：[$kind] $def_if，IP=$ip，网关=${gw:-?}，端口=$desc。" >&2
    echo "当前走无线：组播更容易卡；有线接入后请停止再重新启动推流。" >&2
  else
    echo "发送网卡：[$kind] $def_if，IP=$ip，网关=${gw:-?}，端口=$desc。" >&2
  fi
  printf '%s\n' "$def_if|$ip|$kind|$desc"
}

stream_field() {
  local channel="$1"
  local field="$2"
  python3 - "$CONFIG_PATH" "$channel" "$field" <<'PY'
import json, sys
path, channel, field = sys.argv[1], int(sys.argv[2]), sys.argv[3]
with open(path, encoding="utf-8") as f:
    d = json.load(f)
for s in d["streams"]:
    if int(s["id"]) == channel:
        print(s[field])
        break
else:
    raise SystemExit(f"找不到频道 {channel}")
PY
}

get_record_json() {
  local channel="$1"
  python3 - "$STATE_PATH" "$channel" <<'PY'
import json, sys
path, channel = sys.argv[1], int(sys.argv[2])
with open(path, encoding="utf-8") as f:
    d = json.load(f)
for r in d.get("records", []):
    if int(r.get("id", -1)) == channel:
        print(json.dumps(r, ensure_ascii=False))
        break
PY
}

remove_record() {
  local channel="$1"
  python3 - "$STATE_PATH" "$channel" <<'PY'
import json, sys
path, channel = sys.argv[1], int(sys.argv[2])
with open(path, encoding="utf-8") as f:
    d = json.load(f)
d["records"] = [r for r in d.get("records", []) if int(r.get("id", -1)) != channel]
with open(path, "w", encoding="utf-8") as f:
    json.dump(d, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY
}

upsert_record() {
  python3 - "$STATE_PATH" <<'PY'
import json, sys
path = sys.argv[1]
rec = json.loads(sys.stdin.read())
with open(path, encoding="utf-8") as f:
    d = json.load(f)
recs = [r for r in d.get("records", []) if int(r.get("id", -1)) != int(rec["id"])]
recs.append(rec)
d["schemaVersion"] = 1
d["records"] = recs
with open(path, "w", encoding="utf-8") as f:
    json.dump(d, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY
}

pid_alive() {
  local pid="$1"
  [[ -n "$pid" && "$pid" != "0" ]] && kill -0 "$pid" 2>/dev/null
}

stop_channel() {
  local channel="$1"
  ensure_state
  local rec
  rec="$(get_record_json "$channel" || true)"
  if [[ -z "$rec" ]]; then
    echo "频道$channel 没有本工具的进程记录。"
    write_run_log "INFO" "停止频道$channel：无记录"
    return 0
  fi
  local vlc_pid relay_pid
  vlc_pid="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("pid",0))' "$rec")"
  relay_pid="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("relayPid",0))' "$rec")"
  if pid_alive "$vlc_pid"; then
    kill "$vlc_pid" 2>/dev/null || true
    sleep 0.3
    kill -9 "$vlc_pid" 2>/dev/null || true
  fi
  if pid_alive "$relay_pid"; then
    kill "$relay_pid" 2>/dev/null || true
    sleep 0.3
    kill -9 "$relay_pid" 2>/dev/null || true
  fi
  remove_record "$channel"
  echo "频道$channel 已停止。"
  write_run_log "INFO" "频道$channel 已停止 vlc=$vlc_pid relay=$relay_pid"
}

start_channel() {
  local channel="$1"
  ensure_state
  check_config >/dev/null
  local vlc
  if ! vlc="$(resolve_vlc)"; then
    echo "尚未找到 VLC。请在 config.json 配置 vlcPath，例如 /Applications/VLC.app/Contents/MacOS/VLC" >&2
    write_run_log "ERROR" "未找到 VLC"
    return 1
  fi

  local rec
  rec="$(get_record_json "$channel" || true)"
  if [[ -n "$rec" ]]; then
    local old_pid
    old_pid="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("pid",0))' "$rec")"
    if pid_alive "$old_pid"; then
      echo "频道$channel 进程已运行，PID=$old_pid，不重复启动。"
      return 0
    fi
    stop_channel "$channel" >/dev/null || true
  fi

  local iface_info ifname ip kind desc rest rest2
  iface_info="$(choose_send_iface)"
  ifname="${iface_info%%|*}"
  rest="${iface_info#*|}"
  ip="${rest%%|*}"
  rest2="${rest#*|}"
  kind="${rest2%%|*}"
  desc="${rest2#*|}"

  local group port file ttl local_port
  group="$(stream_field "$channel" group)"
  port="$(stream_field "$channel" port)"
  file="$(stream_field "$channel" file)"
  ttl="$(json_get "$CONFIG_PATH" "int(d.get('ttl',1))")"
  local_port=$((56000 + channel))
  local relay_log="$LOG_DIR/relay-$local_port.log"

  if [[ ! -f "$RELAY_PY" ]]; then
    echo "缺少 udp-relay.py" >&2
    return 1
  fi

  python3 "$RELAY_PY" \
    --group "$group" \
    --port "$port" \
    --local-port "$local_port" \
    --interface-ip "$ip" \
    --ttl "$ttl" \
    --log-path "$relay_log" \
    >/dev/null 2>&1 &
  local relay_pid=$!
  sleep 0.8
  if ! pid_alive "$relay_pid"; then
    write_run_log "ERROR" "中继立即退出 channel=$channel log=$relay_log"
    echo "组播中继启动后立即退出，请查看 $relay_log" >&2
    return 1
  fi

  # VLC: send to local relay; Mac binary is "VLC" not vlc.exe
  "$vlc" \
    --intf dummy \
    --dummy-quiet \
    --ignore-config \
    --no-media-library \
    --no-one-instance \
    --loop \
    --sout-keep \
    --ttl="$ttl" \
    --sout="#std{access=udp,mux=ts,dst=127.0.0.1:$local_port}" \
    "$file" \
    >/dev/null 2>&1 &
  local vlc_pid=$!
  sleep 0.5
  if ! pid_alive "$vlc_pid"; then
    kill "$relay_pid" 2>/dev/null || true
    write_run_log "ERROR" "VLC 立即退出 channel=$channel"
    echo "VLC 启动后立即退出。" >&2
    return 1
  fi

  python3 - "$channel" "$vlc_pid" "$relay_pid" "$vlc" "$file" "$group" "$port" "$local_port" "$ip" "$ifname" "$kind" <<'PY' | upsert_record
import json, sys
channel, vlc_pid, relay_pid, exe, file, group, port, local_port, ip, ifname, kind = sys.argv[1:12]
rec = {
  "id": int(channel),
  "phase": "Running",
  "pid": int(vlc_pid),
  "exe": exe,
  "file": file,
  "group": group,
  "port": int(port),
  "localPort": int(local_port),
  "sendInterface": ip,
  "sendInterfaceAlias": ifname,
  "sendLinkKind": kind,
  "relayPid": int(relay_pid),
  "startTicks": "",
  "commandLine": "",
  "arguments": "",
  "relayCommandLine": f"python3 udp-relay.py --group {group} --port {port} --local-port {local_port} --interface-ip {ip}",
}
print(json.dumps(rec, ensure_ascii=False))
PY

  echo "频道$channel 进程已启动，PID=$vlc_pid，中继PID=$relay_pid，出口=[$kind] $ifname $ip，目标=$group:$port。"
  echo "这只说明进程存在，不证明接收端已收到。"
  write_run_log "INFO" "频道$channel 已启动 vlc=$vlc_pid relay=$relay_pid linkKind=$kind iface=$ifname ip=$ip group=$group port=$port local=$local_port file=$file"
}

show_status() {
  ensure_state
  local channel
  for channel in 1 2; do
    local rec
    rec="$(get_record_json "$channel" || true)"
    if [[ -z "$rec" ]]; then
      echo "频道$channel：无本工具记录。"
      continue
    fi
    python3 - "$rec" <<'PY'
import json, sys, os
r = json.loads(sys.argv[1])
pid = int(r.get("pid") or 0)
alive = False
if pid > 0:
    try:
        os.kill(pid, 0)
        alive = True
    except OSError:
        alive = False
kind = r.get("sendLinkKind", "?")
iface = r.get("sendInterfaceAlias", "")
ip = r.get("sendInterface", "")
state = "进程运行" if alive else "记录的进程已退出"
print(f"频道{r['id']}：{state}，PID={pid}，目标={r.get('group')}:{r.get('port')}，出口=[{kind}] {iface} {ip}。")
PY
  done
  echo "状态仅检查进程，不检查网络发包或接收端画面。"
}

stop_all() {
  stop_channel 1 || true
  stop_channel 2 || true
}

start_all() {
  start_channel 1
  start_channel 2
}

cleanup_on_exit() {
  write_run_log "INFO" "控制窗口退出，停止全部推流"
  echo "正在停止全部推流..."
  stop_all || true
}

print_menu() {
  echo
  echo "VLC 双路 MPEG-TS / UDP 组播控制器（macOS）"
  echo "使用本机已安装的 VLC；在 config.json 配置 vlcPath 与素材路径。"
  echo "启动时会标明出口是[有线]/[无线]；换网卡后需停止再启动。"
  echo
  echo "1 启动全部 | 2 停止全部 | 3 启动频道1 | 4 停止频道1"
  echo "5 启动频道2 | 6 停止频道2 | S 状态 | 0 退出"
  echo "退出会停止本工具启动的全部推流。"
}

rate_watch_loop() {
  while true; do
    sleep 5
    local parts=()
    local f
    for f in "$LOG_DIR"/relay-*.log; do
      [[ -f "$f" ]] || continue
      local line
      line="$(tail -n 1 "$f" 2>/dev/null || true)"
      if [[ "$line" =~ group=([^ ]+).*mbps=([0-9.]+).*send_errors=([0-9]+) ]]; then
        parts+=("${BASH_REMATCH[1]} ${BASH_REMATCH[2]} Mbps，错误 ${BASH_REMATCH[3]}")
      fi
    done
    if ((${#parts[@]})); then
      local joined
      joined="$(IFS=' | '; echo "${parts[*]}")"
      echo "[$(date '+%H:%M:%S')] 发送 $joined"
    fi
  done
}

menu_loop() {
  ensure_state
  write_run_log "INFO" "控制器启动 action=Menu pid=$$"
  trap cleanup_on_exit EXIT INT TERM
  rate_watch_loop &
  local rate_pid=$!
  trap 'kill "$rate_pid" 2>/dev/null || true; cleanup_on_exit' EXIT INT TERM
  while true; do
    print_menu
    local choice
    read -r -p "请选择: " choice || choice=0
    case "$choice" in
      1) start_all ;;
      2) stop_all ;;
      3) start_channel 1 ;;
      4) stop_channel 1 ;;
      5) start_channel 2 ;;
      6) stop_channel 2 ;;
      S|s) show_status ;;
      0|q|Q)
        kill "$rate_pid" 2>/dev/null || true
        trap - EXIT INT TERM
        cleanup_on_exit
        exit 0
        ;;
      *) echo "请选择菜单中的选项。" ;;
    esac
  done
}

main() {
  if [[ ! -f "$CONFIG_PATH" ]]; then
    echo "缺少 config.json" >&2
    exit 1
  fi
  case "$ACTION" in
    Menu) menu_loop ;;
    StartAll) ensure_state; start_all ;;
    StopAll) ensure_state; stop_all ;;
    Start1) ensure_state; start_channel 1 ;;
    Start2) ensure_state; start_channel 2 ;;
    Stop1) ensure_state; stop_channel 1 ;;
    Stop2) ensure_state; stop_channel 2 ;;
    Status) ensure_state; show_status ;;
    Validate) check_config; echo "配置静态检查通过；未运行 VLC、未发包。" ;;
    *)
      echo "未知动作：$ACTION" >&2
      echo "用法: ./vlc-multicast.sh [Menu|StartAll|StopAll|Start1|Start2|Stop1|Stop2|Status|Validate]" >&2
      exit 1
      ;;
  esac
}

main
