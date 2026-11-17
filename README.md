# 魅族定量停充 (Meizu Charge Control)

适用于 **魅族 18 / 18 Pro / 18s**（高通 pmic_glink + 魅族 charger 扩展）的
Magisk / KernelSU / APatch 模块，实现「到设定电量停充、落到设定电量恢复」的循环。

## 许可与来源

本仓库原创实现和文档按 [MIT License](LICENSE) 授权，允许修改和再分发；分发时请保留版权及许可声明。
旧 QSC 模块仅作为行为参考，其作者标注为“top大佬(酷安)”，原包未附许可证；本仓库不代表旧项目，
也不对其代码授予许可。来源说明见 [NOTICE](NOTICE)，贡献方式见 [CONTRIBUTING.md](CONTRIBUTING.md)。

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
- usb_retry_switch：USB 自动恢复开关，1 开启（默认），0 关闭；不影响定量停充
- usb_retry_wait：USB 有供电但未启用 RNDIS/USB 网络共享时的端口重置等待秒数，默认 30
- usb_retry_max：USB 端口重置最大次数，默认 2，上限为 2（设为 0 可关闭）

## 状态查看

- 模块管理器里显示的 description 就是实时状态（充电中 / 停充中 / 未插电 / 已关闭）
- 日志：/data/adb/modules/meizu_charge_control/log.log

## 临时开关

    su -c 'touch /data/adb/modules/meizu_charge_control/off'
    su -c 'rm /data/adb/modules/meizu_charge_control/off'

## 路由器上电后的 USB 恢复

模块额外监测 USB 外部供电和 Android Tethering 服务的下游接口状态。
只有 `dumpsys tethering` 中 `rndis0` 等 RNDIS 接口处于 `TetheredState` 且 `lastError = 0`，
才认为 USB 网络共享已启动。`sys.usb.state=rndis,adb` 只是 gadget 配置，不能单独证明共享可用。
有外部供电但 Tethering 未报告成功时，等待 `usb_retry_wait` 秒后调用
`svc usb resetUsbGadget` 重置/重新枚举 USB gadget；之后仍未成功则按相同间隔重试，
最多 `usb_retry_max` 次（最多两次）。这会短暂断开 USB 数据连接（包括 ADB），但不会重启手机、
改变已配置的 USB 功能或写入充电控制节点。
配置位于 `config.conf`：等待值限制为 1-3600 秒，重试次数限制为 0-2 次。修改后无需重启，
USB 看护脚本会在之后的检查中读取新配置。

日志：`/data/adb/modules/meizu_charge_control/usb-retry.log`，记录 gadget 配置、Tethering
接口状态/错误，以及每次重置命令的结果。重置只能让系统重新枚举，不能代替用户打开 USB 网络共享；
若共享被系统设置关闭，重试不会擅自开启它。
本功能与主控服务一同在模块启动后运行；模块安装或更新不要求为了测试而强制重启手机。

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
