# MyView Lidar Bridge — ROS (Pi5 + Mid-360 直连)

在树莓派 5 上运行 Livox 官方 ROS1 栈（`livox_ros_driver2` + `hku-mars/Point-LIO`），通过 Python relay 推送到 MyView 调度机的 `/ws/lidar`。

## 拓扑

```
[Mid-360s 192.168.1.108] ──网线 UDP──► [Pi5 eth0 = 192.168.1.2]
                                      │
                                      │ WebSocket (局域网)
                                      ▼
                         [MyView 调度机 LAN_IP:3000]
                                      │
                                      ▼
                              [浏览器 三维建模]
```

Pi5 负责：收 Mid-360 点云/IMU → Point-LIO 算轨迹 → WebSocket 上行
MyView 只负责：接收、扇出、浏览器展示

## Pi5 前置条件

1. **Raspberry Pi OS 64-bit**（Bookworm 或 Ubuntu 22.04/24.04 + Docker）
2. **eth0 静态 IP `192.168.1.2/24`**（Mid-360 默认认为 PC 在此地址）
3. **wlan0 静态 IP `192.168.1.61/24`**（连 MyView 调度机；**不要改**，除非明确要求）
4. **Docker** 原生 Linux（`network_mode: host`）
5. Pi 与 MyView 调度机在同一局域网，且调度机 **TCP 3000** 对 Pi 可达

### eth0 静态 IP 示例（dhcpcd）

```
interface eth0
static ip_address=192.168.1.2/24
# eth0 不要设 default gateway — 局域网走 WiFi
```

若 Pi 同时用 **eth0 连 Mid-360** 和 **WiFi 连 MyView**（都在 192.168.1.0/24），必须做路由拆分，否则 Mid-360 先上电时访问调度机会走错网卡。容器启动时会自动执行 `scripts/fix-routes.sh`（`FIX_ROUTES=true`），也可在宿主机手动运行。

### 两个固定 WiFi 环境之间切换（公司网 / 自组网现场）

这台 Pi 会在两个环境之间来回搬动：公司局域网（有公网，调试用）和现场自组网（固定、无公网，部署用）。两边故意配成**完全相同的网段/IP**（wlan0 都是 `192.168.1.60`，MyView 都是 `192.168.1.100`），所以 `.env` 不用为两个环境分别维护，只有 wlan0 具体连哪个 WiFi 不同：

| NM connection | SSID | 是否有公网 |
|---|---|---|
| `netplan-wlan0-CU_LONGQR_5G` | `CU_LONGQR_5G` | 有（调试用） |
| `mesh_mid_ap` | `mesh_mid_ap` | 无（现场固定网络） |

两个 profile 都设了 `autoconnect: yes`，所以**大多数情况下不需要手动切换**——把 Pi 带到哪个 SSID 的信号范围内，NetworkManager 会自动认出并连接对应网络。

如果要强制手动切换（比如两个 SSID 信号都收得到，或者要排障）：

```bash
sudo nmcli connection up mesh_mid_ap      # 切到现场自组网
sudo nmcli connection up netplan-wlan0-CU_LONGQR_5G   # 切回公司网
```

**注意**：自组网现场没有公网，不要在现场跑 `docker compose build`（会卡在 `git clone`/`apt-get`）。镜像永远在有公网的环境构建好，现场只做 `docker compose up -d` / `restart` / `logs`。

可选：安装 WiFi 自动重连看门狗和网络状态日志（掉线后自动在两个已知网络间重试，不改 IP、不重启 NetworkManager）：

```bash
sudo cp scripts/wifi-reconnect-watchdog.service scripts/wifi-reconnect-watchdog.timer \
        scripts/network-status-logger.service scripts/network-status-logger.timer \
        /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now wifi-reconnect-watchdog.timer network-status-logger.timer
```

### Mid-360 / Mid-360s 的 IP

出厂静态 IP 为 `192.168.1.1XX`，`XX` 是设备序列号（SN）末两位（机身标签或 Livox Viewer 2 里可查）。设置到 `.env` 的 `LIDAR_IP`。

> **注意**：Livox 有两代协议：`MID360`（dev_type=9，较早）和 `Mid360s`（dev_type=35，较新变体）。`entrypoint.sh` 生成的 `/tmp/MID360_config.json` 默认按 **Mid360s**（数组形式 `host_net_info` + `"Mid360s"` key）配置。如果你的设备是老款 `MID360`，用错 key/schema 会导致 SDK 握手永远卡在广播阶段（设备一直重复自报文，点云/IMU 永远不来）——如需切换，改 `entrypoint.sh` 里生成 JSON 那一段（有详细注释）。不确定型号时，可用 `tcpdump` 抓包解码 `56000` 端口的握手应答，`data[1]` 字节即 `dev_type`（9=MID360，35=Mid360s）。

## 部署步骤

### 1. 拷贝目录到 Pi5

将本仓库的 `lidar-bridge-ros/` 目录复制到 Pi（git clone 或 scp 均可）。

### 2. 配置 `.env`

```bash
cd lidar-bridge-ros
cp .env.example .env
nano .env
```

必改项：

| 变量 | 说明 |
|------|------|
| `MYVIEW_SERVER_URL` | 调度机地址，如 `ws://192.168.1.100:3000` |
| `PC_IP` | 保持 `192.168.1.2`（Pi eth0） |
| `LIDAR_IP` | Mid-360 地址，默认 `192.168.1.108`（按 SN 末两位改） |

可选：`MYVIEW_BRIDGE_TOKEN` 与调度机 `LIDAR_BRIDGE_TOKEN` 一致。

开机顺序相关（已内置，一般不用改）：

| 变量 | 说明 |
|------|------|
| `FIX_ROUTES` | 自动拆分 Mid-360 / MyView 路由，默认 `true` |
| `LAN_INTERFACE` | 连 MyView 的网卡，`auto` 自动检测（默认） |
| `LIDAR_UDP_WARMUP_S` | Mid-360 ping 通后再等秒数（UDP 稳定），默认 `5` |
| `IMU_SETTLE_S` | 静止等待秒数，默认 `8`（会执行两次） |
| `RELAY_POSE_SETTLE_S` | relay 开始推轨迹前的额外等待，默认 `8` |

### 3. 构建并启动

```bash
docker compose build    # 首次约 15–30 分钟（clone + catkin build）
docker compose up -d
docker compose logs -f
```

成功日志示例：

```
[entrypoint] wlan0 has IPv4
[fix-routes] route-get 192.168.1.100 via wlan0
[entrypoint] lidar reachable
[entrypoint] MyView TCP reachable
[entrypoint] post-restart IMU settle (8s)…
[entrypoint] pipeline ready — Lidar stack calibrated
[relay] connected
[relay] pose gate ready — forwarding initialized poses
```

**Mid-360 和 Pi 任意顺序上电即可**。Pi 先开时会先等 WiFi → 等 Mid-360 → 等 MyView 可达 → 再启动算法；全程约 30–40 秒，**校准完成后再移动**。

可选：用 systemd 托管（修改 `scripts/lidar-bridge.service` 里的路径后）：

```bash
sudo cp scripts/lidar-bridge.service /etc/systemd/system/
sudo systemctl enable --now lidar-bridge
```

### 4. MyView 调度机

1. 启动 MyView server（`node index.js` 或 `start.bat`）
2. 浏览器登录 → **三维建模** → **实时雷达点云**
3. 等待校准完成（轨迹 `init=1`）后再移动设备

### 5. 诊断

Pi 上：

```bash
curl http://<调度机IP>:3000/api/lidar/preflight
# 应返回 hasProducer: true, textCounts.pose 增长
```

调度机（需登录 session）：

```bash
curl -H "Authorization: Bearer <token>" http://localhost:3000/api/lidar/status
```

若点云/IMU 迟迟不来，先确认握手是否卡在广播阶段（Mid-360 vs Mid360s 协议不匹配是最常见原因，见上文）：

```bash
docker exec <container> rostopic hz /livox/imu     # 应该有输出
sudo tcpdump -i eth0 -n udp port 56000              # 看设备是否在不停广播、host 是否回应
```

## 注意事项

- **不要与 Livox Viewer / 官方 PC 软件同时运行**（争抢 UDP 56000-56501）
- 轨迹来自 Point-LIO `/aft_mapped_to_init`，不是 IMU 积分
- **点云坐标系**：relay 默认转发 Point-LIO 的**世界系已配准点云** `/cloud_registered`（`RELAY_CLOUD_TOPIC`），不是雷达原始扫描 `/livox/lidar`。原始扫描以雷达为原点、随设备移动始终缩在原点附近，而轨迹是世界系累加坐标——两者坐标系不同会出现"轨迹飞出点云空间"。已配准点云与 odom 同一世界系，因此点云、轨迹、设备对齐、累积能拼成图
- `docker-compose.yml` 使用 **`network_mode: host`**，仅适用于 Pi 原生 Linux Docker
- **断网缓存续传**（默认开）：断线时 pose 全量落盘，点云按 `1 Hz`、每帧约 `800` 点抽稀写入 `./data/offline-buffer` 环形缓冲（默认约 1.5 GiB，写满删最旧）；重连后限速补传。可用 `RELAY_OFFLINE_BUFFER=false` 关闭
- Mid-360 断线重连后会自动重启 Point-LIO 并重新校准（`watchdog`）
- 点云默认单帧显示；浏览器内可切换 **3s / 10s / 30s 累积** 提高静止扫描密度
- `build` 时 `git clone` 报 `server certificate verification failed. CAfile: none`：无法访问 github 或 TLS 被拦截。在 `.env` 里把 `LIVOX_SDK2_REPO`/`LIVOX_DRIVER2_REPO`/`POINT_LIO_REPO` 换成可达镜像（推荐），或可信网络下临时 `GIT_SSL_NO_VERIFY=1`，再重新 build（见 `.env.example`）

## 架构

```
┌──────── docker (host network) ──────────────────┐
│  roslaunch bringup.launch                         │
│    livox_ros_driver2 → /livox/lidar, /livox/imu │
│    point_lio         → /aft_mapped_to_init      │
│                      → /cloud_registered         │
│  relay.py → MyView WebSocket                      │
└───────────────────────────────────────────────────┘
```

上游算法**零修改**（Point-LIO 仅打了一处 `livox_ros_driver` → `livox_ros_driver2` 的 include/包名 sed 补丁，见 `Dockerfile`）；relay 将 ROS topic 转为 MyView ULDR 二进制 + JSON pose/imu/status。

## 参考

- [Livox-SDK2](https://github.com/Livox-SDK/Livox-SDK2)
- [livox_ros_driver2](https://github.com/Livox-SDK/livox_ros_driver2)
- [Point-LIO](https://github.com/hku-mars/Point-LIO)
