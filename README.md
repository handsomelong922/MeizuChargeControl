# 魅族定量停充 (Meizu Charge Control)

适用于 **魅族 18 / 18 Pro / 18s**（高通 pmic_glink + 魅族 charger 扩展）的
Magisk / KernelSU / APatch 模块，实现「到设定电量停充、落到设定电量恢复」的循环。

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

模块采用的方案：hlos_chg_disable=1 锁死不充电，再每隔 pulse_interval
秒把 cmd_discharging 置 1 维持真放电。这样电量会真的往下走。

## 配置

编辑 /data/adb/modules/meizu_charge_control/config.conf，改完即生效，无需重启。

- power_stop：电量 >= 该值停充
- power_start：电量 <= 该值恢复充电（必须小于 power_stop）
- pulse_interval：停充期间放电脉冲间隔（秒），默认 8
- temperature_switch：温控开关
- temperature_stop：温度 >= 该值停充
- temperature_start：温度 <= 该值恢复（建议比日常待机温度低 2℃ 以上）
- resume_timeout：恢复充电最长等待秒数
- loop_interval：主循环间隔秒数

## 状态查看

- 模块管理器里显示的 description 就是实时状态（充电中 / 停充中 / 未插电 / 已关闭）
- 日志：/data/adb/modules/meizu_charge_control/log.log

## 临时开关

    su -c 'touch /data/adb/modules/meizu_charge_control/off'
    su -c 'rm /data/adb/modules/meizu_charge_control/off'

## 恢复原状

    su -c 'rm /data/adb/modules/QuantitativeStopCharging_switch/disable'
    su -c 'echo 0 > /sys/class/meizu/charger/hlos_chg_disable'
    su -c 'echo 0 > /sys/class/meizu/charger/cmd_discharging'

卸载模块时 uninstall.sh 会自动把两个节点清零，不会留下充不进电的状态。

## 注意

- 停充后由电池供电，属于正常放电，电量下降是预期行为。
- 若停充后电量长时间不动，把 pulse_interval 调小（如 6）再观察。
- 温度保护默认 45℃ 停、37℃ 恢复。若日常待机就在 38-41℃，
  不要设成 40，否则会与电量停充互相拉扯。
