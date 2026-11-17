#!/system/bin/sh
# 开机自启 + 守护：等系统与充电驱动就绪后拉起主控循环，进程异常退出时自动重启
MODDIR=${0%/*}
SVC_PIDF="$MODDIR/service.pid"

chmod 0755 "$MODDIR/qsc.sh" 2>/dev/null
chmod 0755 "$MODDIR/usb-retry.sh" 2>/dev/null
chmod 0644 "$MODDIR/config.conf" 2>/dev/null
chmod 0644 "$MODDIR/module.prop" 2>/dev/null

# 单实例保护
if [ -f "$SVC_PIDF" ]; then
	_old=$(cat "$SVC_PIDF" 2>/dev/null | tr -d ' \r\n')
	if [ -n "$_old" ] && [ "$_old" != "$$" ] && [ -d "/proc/$_old" ]; then
		_cmd=$(tr '\0' ' ' <"/proc/$_old/cmdline" 2>/dev/null)
		case "$_cmd" in
		*service.sh*)
			exit 0
			;;
		esac
	fi
fi
echo "$$" >"$SVC_PIDF" 2>/dev/null

i=0
while [ "$(getprop sys.boot_completed)" != "1" ] && [ $i -lt 120 ]; do
	sleep 2
	i=$((i + 1))
done
sleep 20

# USB cable-only recovery is isolated from the charge-control loop.
USB_RETRY_PIDF="$MODDIR/usb-retry.pid"
if [ -x "$MODDIR/usb-retry.sh" ]; then
	_usb_old=$(cat "$USB_RETRY_PIDF" 2>/dev/null | tr -d ' \r\n')
	if [ -z "$_usb_old" ] || [ ! -d "/proc/$_usb_old" ]; then
		"$MODDIR/usb-retry.sh" >/dev/null 2>&1 &
		echo "$!" >"$USB_RETRY_PIDF" 2>/dev/null
	fi
fi

while true; do
	# 模块被停用时不启动
	if [ -f "$MODDIR/disable" ]; then
		sleep 30
		continue
	fi
	MODDIR="$MODDIR" "$MODDIR/qsc.sh"
	sleep 10
done
