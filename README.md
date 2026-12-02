# 魅族定量停充 (Meizu Charge Control)

适用于 **魅族 18 / 18 Pro / 18s**（高通 pmic_glink + 魅族 charger 扩展）的
Magisk / KernelSU / APatch 模块，实现「到设定电量停充、落到设定电量恢复」的控制。

默认是**纯旁路直供（Battery Idle Mode）**：充到 55% 后停止给电池充电，
外部电源继续给主板和热点供电，电池不充不放；电量为 50% 及以下才补电回 55%。
这适合 24 小时插电开热点的机器。

## 为什么原 QSC 模块无效

原模块靠 find 扫一批通用 sysfs 节点（batt_slate_mode、input_suspend、
charge_disable 等）。魅族 18 系列一个都没有，它只扫到了
/sys/devices/platform/main_touch.0/charge_enable_node（触摸屏的充电使能，
和电池无关，读取还会 I/O error）。

所以原模块日志里一直打印「停止充电」，实际上什么都没做。

## 本机实测到的真实节点

- `h=`  /sys/class/meizu/charger/hlos_chg_disable
  写 1 = 停充（充电器直供，电量计冻结）；写 0 = 恢复。可锁存，长期有效。
- `d=`  /sys/class/meizu/charger/cmd_discharging
  写 1 = 停充并强制电池放电（真掉电）；写 0 = 恢复。

cmd_discharging 有三个坑，都实测过：

1. 单独使用约 15 秒后被系统自动恢复充电，不能独立维持。
2. 写入是同步等固件 ACK，连续写会返回 -110（ETIMEDOUT），
   内核日志：Failed to disable cmd_discharging ... rc = -110。
3. 停充后 usb/online 会变成 0，dumpsys battery 的 powered 也变 false，
   所以判断「有没有插线」只能看 VBUS 电压。

两种方案（由 `bypass_mode` 选择）：

- `bypass_mode=1`（默认，纯旁路直供）：hlos_chg_disable=1 锁死不充电，
  cmd_discharging 始终保持 0。电池不充不放，电量稳定停在 power_stop 附近。
- `bypass_mode=0`（旧版脉冲放电）：hlos_chg_disable=1 锁死不充电，
  再每隔 pulse_interval 秒把 cmd_discharging 置 1 维持真放电，
  一路耗到 power_start 再恢复充电。

## 配置

编辑 /data/adb/modules/meizu_charge_control/config.conf，改完即生效，无需重启。

- bypass_mode：1 纯旁路直供（默认，适合长期插电热点机）；0 旧版脉冲放电循环
- power_stop：电量 >= 该值停充（默认 55）
- power_start：电量 <= 该值恢复充电（默认 50，必须小于 power_stop）
- pulse_interval：强制放电脉冲间隔（秒），默认 8，仅 bypass_mode=0 生效
- temperature_switch：温控开关
- temperature_stop：温度 >= 该值停充（优先级高于电量控制）
- temperature_start：因温度停充后，温度 <= 该值才恢复（建议比日常待机温度低 2℃ 以上）
- resume_timeout：恢复充电最长等待秒数
- loop_interval：主循环间隔秒数

### 自动校准（v1.2.0 新增）

长期锁在 50%~55% 会让库仑计漂移，模块默认每 30 天做一次完整校准：

1. **阶段 1/3**：脉冲放电至 `calibration_low`（默认 30%）
2. **阶段 2/3**：正常充满 100%，并继续饱和充电 `calibration_topoff_mins` 分钟
3. **阶段 3/3**：再次脉冲放电回落至 `power_stop`（55%），然后恢复纯旁路直供

校准期间 `description` 会显示 `[ 自动校准 1/3: 放电至30% ]` 等实时阶段。
校准的放电阶段会显式写 `cmd_discharging=1` 脉冲，与 `bypass_mode` 无关；
其余时间仍严格保持 `cmd_discharging=0`。

- calibration_switch：1 开启（默认）/ 0 关闭
- calibration_interval_days：校准周期天数（默认 30）
- calibration_hour：允许启动校准的本地整点（默认 2 = 02:00 之后；-1 = 到期立即）
- calibration_low：放电目标下限（默认 30）
- calibration_topoff_mins：满电后饱和充电分钟数（默认 15）
- calibration_timeout_hours：单次校准最长耗时（默认 18 小时，超时中止并顺延到下一周期）

首次安装或 `last_calib_ts` 非法时会自动写入当前时间，不会刚刷入就触发校准。
校准期间拔线、模块关闭会中止校准并顺延 6 小时（`calib.snooze`），
避免「中止后立刻从头再来」；两个控制节点会归零，不会卡在放电状态。

温度 >= `temperature_stop` 或温度读取失败时，校准会被**暂停**：
阶段进度保存在 `calib.pause`，模块转入温控旁路停充；
等温度降到 `temperature_start` 后自动从原阶段继续（不会从 30% 重跑）。

校准超时、跨重启计时都用单调时钟（`/proc/uptime` + `boot_id`），
NTP 校时跳变不会误判；系统时间未同步（1970）时不会启动校准。

### 日志轮转（v1.2.0 新增）

- log_max_lines：`log.log` 最大行数（默认 500，`0` = 不限制）
- 超过上限时自动截取最后 200 行，先写 `log.log.tmp` 再原子覆盖

## 状态查看

- 模块管理器里显示的 description 就是实时状态
  （充电中 / 旁路直供中 / 温控旁路停充 / 停充中 / 未插电 / 已关闭）
- 日志：/data/adb/modules/meizu_charge_control/log.log
- 日志只在状态切换时写入，旁路保持期间不会重复刷写
- 日志超过 `log_max_lines` 会自动裁剪，长期挂机不会撑爆存储

## 临时开关

    su -c 'touch /data/adb/modules/meizu_charge_control/off'
    su -c 'rm /data/adb/modules/meizu_charge_control/off'

## 恢复原状

    su -c 'rm /data/adb/modules/meizu_charge_control/disable'
    su -c 'echo 0 > /sys/class/meizu/charger/hlos_chg_disable'
    su -c 'echo 0 > /sys/class/meizu/charger/cmd_discharging'

卸载模块时 uninstall.sh 会自动把两个节点清零，不会留下充不进电的状态。

## 注意

- 默认旁路直供下电池不充不放，电量长时间停在 power_stop 附近是正常现象。
- 若想恢复旧版「真放电到 power_start」的行为，把 bypass_mode 改成 0。
- 温度保护默认 45℃ 停、37℃ 恢复。若日常待机就在 38-41℃，
  不要设成 40，否则会与电量停充互相拉扯。
- 电量补电（<= power_start）只要求温度低于 temperature_stop，
  不会因为降不到 temperature_start 而卡住；temperature_start 仅用于温控停充的恢复。
- 温控停充期间若电池温度节点瞬时读取失败，模块会保持停充而不是恢复充电。
- 旁路直供模式下全程不写 cmd_discharging，可避免内核 -110 超时。
- 自动校准默认开启，30 天一次，凌晨 2 点后启动，约需 10~14 小时（路由器 USB 慢充）。
  如果不想让它自动放电，把 `calibration_switch` 改成 0 即可。
