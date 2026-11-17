#!/system/bin/sh
# 卸载模块时确保恢复充电，避免留下停充状态
MODDIR=${0%/*}
[ -e /sys/class/meizu/charger/hlos_chg_disable ] && echo 0 > /sys/class/meizu/charger/hlos_chg_disable
[ -e /sys/class/meizu/charger/cmd_discharging ] && echo 0 > /sys/class/meizu/charger/cmd_discharging
pkill -f "$MODDIR/qsc.sh" 2>/dev/null
pkill -f "$MODDIR/usb-retry.sh" 2>/dev/null
exit 0
