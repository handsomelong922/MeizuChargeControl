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

## 状态查看

- 模块管理器里显示的 description 就是实时状态
  （充电中 / 旁路直供中 / 温控旁路停充 / 停充中 / 未插电 / 已关闭）
- 日志：/data/adb/modules/meizu_charge_control/log.log
- 日志只在状态切换时写入，旁路保持期间不会重复刷写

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
