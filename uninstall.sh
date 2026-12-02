#!/system/bin/sh
# 卸载模块时确保恢复充电，避免留下停充状态
MODDIR=${0%/*}

# 先停守护与主控，避免清零后又被拉起写 1
pkill -f "$MODDIR/service.sh" 2>/dev/null
pkill -f "$MODDIR/qsc.sh" 2>/dev/null

[ -e /sys/class/meizu/charger/hlos_chg_disable ] && echo 0 > /sys/class/meizu/charger/hlos_chg_disable
[ -e /sys/class/meizu/charger/cmd_discharging ] && echo 0 > /sys/class/meizu/charger/cmd_discharging

# 清理运行时残留（校准状态 / 日志临时文件），避免重装时被旧状态干扰
rm -f "$MODDIR/log.log.tmp" "$MODDIR/calib.state" "$MODDIR/calib.topoff" \
	"$MODDIR/calib.pause" "$MODDIR/calib.snooze" 2>/dev/null
exit 0
