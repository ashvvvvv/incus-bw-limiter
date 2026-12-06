# incus-bw-limiter

面向 Incus 宿主机的容器级动态带宽限速器（基于 Linux `tc` + 滑动流量窗口）。

持续监控宿主机上所有运行中 Incus 容器的 `veth` 流量，自动读取每个容器的套餐带宽作为基准（**不修改 Incus 容器配置**，与管理面板零冲突）。当容器持续跑满带宽达到阈值时，按阶梯自动降速，并在惩罚周期到期后自动恢复原套餐带宽。

## 核心规则

- **流量口径**：任意单向峰值（出站或入站任意方向达标即触发），直接从宿主机 `/sys/class/net/<veth>/statistics/` 读取，零侵入容器。
- **阈值公式**：
  $$\text{阈值流量 (bytes)} = \frac{\text{当前限速带宽 (bit/s)}}{8} \times \text{窗口时间 (s)} \times \text{占比系数}$$
- **阶梯降速机制**（以 `40Mbit` 套餐为例，默认配置）：
  | 阶段 | 判定窗口 | 满载系数 | 40Mbit 流量阈值 | 触发后限速 |
  | --- | --- | --- | --- | --- |
  | 正常 → L1 | 15 分钟 | `0.80` (80%) | ≥ 3.60 GB | `20Mbit` (1/2) |
  | L1 → L2 | 30 分钟 | `0.90` (90%) | ≥ 4.05 GB | `10Mbit` (1/4) |
  | L2 → L3 | 30 分钟 | `0.90` (90%) | ≥ 2.03 GB | `5Mbit` (1/8) |
  | L3 → L4 | 30 分钟 | `0.90` (90%) | ≥ 1.01 GB | `2.5Mbit` (1/16) |
  | L4 → L5 | 30 分钟 | `0.90` (90%) | ≥ 506 MB | `2Mbit`（保底） |
- **累犯恢复时长递增**：
  - 第 1 次触发：**3 小时**后恢复原套餐
  - 第 2 次触发：**6 小时**后恢复原套餐
  - 第 3 次触发：**12 小时**后恢复原套餐
  - 第 4 次及以上：**24 小时**后恢复原套餐
  - 连续 **7 天**（`168h`，可配置）无违规自动清零累犯次数。
- **防重启绕过**：限速状态与恢复时间持久化存储在 `/var/lib/incus-bw-limiter/state.json`，若容器重启导致 `veth` 重建、`tc` 复位，守护进程将在下一个轮询周期（默认 15s）自动补回限速。

## 环境要求

- Linux 宿主机（已运行 Incus，且容器 `eth0` 配置了 `limits.egress` / `limits.ingress` / `limits.max`）
- Python 3.8+（仅使用标准库，零第三方依赖）
- `iproute2`（`tc` 命令）与 `systemd`

## 一键安装

```bash
curl -fsSL https://raw.githubusercontent.com/ashvvvvv/incus-bw-limiter/main/install.sh | sudo bash
```

或克隆仓库后本地安装：

```bash
git clone https://github.com/ashvvvvv/incus-bw-limiter.git
cd incus-bw-limiter
sudo bash install.sh
```

## 常用命令

```bash
# 查看所有容器的套餐带宽、实时 tc 限速、近 1 分钟速率、窗口进度与恢复倒计时
incus-bw-limiter status
incus-bw-limiter status --json

# 查看服务日志（自动按 10MB × 5 轮转）
tail -f /var/log/incus-bw-limiter.log
journalctl -u incus-bw-limiter -f

# 手动对指定容器限速（例：L1 档，3 小时后恢复）
incus-bw-limiter throttle <container-name> --level 1 --hours 3

# 手动解除指定容器限速并恢复原套餐
incus-bw-limiter unthrottle <container-name>
incus-bw-limiter unthrottle <container-name> --reset-strikes

# 一键恢复本机所有容器至原套餐带宽
incus-bw-limiter restore-all

# 清零累犯次数
incus-bw-limiter reset-strikes <container-name>
incus-bw-limiter reset-strikes --all

# 运行内置状态机自测
incus-bw-limiter selftest
```

## 配置说明

配置文件位于 `/etc/incus-bw-limiter/config.json`，**修改后 15 秒内自动热加载**，无需重启服务：

```json
{
  "poll_interval_sec": 15,
  "initial_window_sec": 900,
  "stepdown_window_sec": 1800,
  "initial_utilization_threshold": 0.80,
  "stepdown_utilization_threshold": 0.90,
  "halve_factor": 0.5,
  "min_rate_mbit": 2.0,
  "penalty_hours": [3, 6, 12, 24],
  "strike_reset_hours": 168,
  "dry_run": false,
  "incus_socket": "",
  "nic_name": "eth0",
  "exclude_containers": [],
  "state_path": "/var/lib/incus-bw-limiter/state.json",
  "log_path": "/var/log/incus-bw-limiter.log",
  "tc_tolerance_ratio": 0.02,
  "prune_missing_days": 14
}
```

| 参数 | 说明 |
| --- | --- |
| `initial_window_sec` | 正常 → L1 的滑动窗口时长（秒），默认 `900`（15 分钟） |
| `stepdown_window_sec` | L1 → L2 → L3… 的滑动窗口时长（秒），默认 `1800`（30 分钟） |
| `initial_utilization_threshold` | 首档触发系数，默认 `0.80` |
| `stepdown_utilization_threshold` | 二档及以后触发系数，默认 `0.90` |
| `min_rate_mbit` | 最低保底限速（Mbit/s），默认 `2.0` |
| `penalty_hours` | 按累犯次数对应的恢复小时数列表，默认 `[3, 6, 12, 24]` |
| `strike_reset_hours` | 连续无违规后清零累犯的小时数，`0` 表示不清零 |
| `exclude_containers` | 白名单容器名数组，跳过监控与限速 |
| `dry_run` | 设为 `true` 时仅记录触发日志，不修改实际 `tc` 规则 |

## 卸载

卸载前会自动恢复所有容器的 `tc` 至原套餐带宽：

```bash
curl -fsSL https://raw.githubusercontent.com/ashvvvvv/incus-bw-limiter/main/install.sh | sudo bash -s -- --uninstall
```

## License

MIT
