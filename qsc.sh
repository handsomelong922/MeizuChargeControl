#!/system/bin/sh
# ==========================================================================
# 魅族定量停充 / Meizu Charge Control  ——  主控循环
#
# 适用：魅族 18 / 18 Pro / 18s（高通 pmic_glink + meizu charger 扩展）
#
# ---------------------------------------------------------------------------
# 实测行为（MEIZU 18 Pro / Android 13 / SD888+，全部由本机验证）
#
# 1) /sys/class/meizu/charger/hlos_chg_disable      「旁路停充」
#      写 1 -> 停止给电池充电，改由充电器直接供电
#              usb/online 变 0，状态变 Discharging，但 charge_counter 冻结不动
#      写 0 -> 恢复正常充电
#      特性：可锁存，读回就是 1，长期保持（实测 2 分钟以上不掉）
#
# 2) /sys/class/meizu/charger/cmd_discharging       「强制放电」
#      写 1 -> 停止充电并强制由电池供电，charge_counter 真实下降
#      写 0 -> 结束放电
#      特性 A：单独使用时约 15 秒后被系统自动恢复充电（不能独立维持）
#      特性 B：写入是「同步等固件 ACK」，连续写会 ETIMEDOUT 返回 -110
#              内核日志：Failed to disable cmd_discharging ... rc = -110
#              间隔 3 秒以上重试即可成功
#      特性 C：读回值会锁存（放电期间读回为 1），可用来判断当前是否在放电
#
# 3) 组合方案（本模块采用，已实测）：
#      hlos=1 锁死「不充电」，再每 8 秒把 cmd_discharging 置 1 强制真放电
#      -> usb/online 保持 0，charge_counter 持续下降
#      -> 手机真的在耗电，可以一路耗到 power_start 再恢复
#
# 4) 停充后 usb/online = 0，所以「是否插着充电器」只能用 VBUS 电压判断
#      （dumpsys battery 的 powered 字段同样会变成 false，不可用）
# ==========================================================================

MODDIR=${MODDIR:-${0%/*}}
[ -d "$MODDIR" ] || MODDIR=/data/adb/modules/meizu_charge_control

CONF="$MODDIR/config.conf"
LOG="$MODDIR/log.log"
STATEF="$MODDIR/state"
PROPF="$MODDIR/module.prop"
PIDF="$MODDIR/qsc.pid"

PS=/sys/class/power_supply
CHG=/sys/class/meizu/charger

N_CAP="$PS/battery/capacity"
N_TEMP="$PS/battery/temp"
N_CUR="$PS/battery/current_now"
N_STATUS="$PS/battery/status"
N_CTR="$PS/battery/charge_counter"
N_USB_ON="$PS/usb/online"
N_VBUS="$PS/usb/voltage_now"
N_HOLD="$CHG/hlos_chg_disable"
N_DISCH="$CHG/cmd_discharging"

# ---------------------------------------------------------------- 基础工具
cfg() {
	_k=$1
	_d=$2
	_v=$(grep -E "^[[:space:]]*$_k[[:space:]]*=" "$CONF" 2>/dev/null | tail -n 1 | sed 's/^[^=]*=//' | tr -d ' \t\r')
	[ -z "$_v" ] && _v=$_d
	echo "$_v"
}

rd() { cat "$1" 2>/dev/null | tr -d '\r\n '; }

wr() {
	[ -e "$1" ] || return 1
	echo "$2" > "$1" 2>/dev/null
	return $?
}

is_num() {
	case "$1" in
	'' | *[!0-9-]*) return 1 ;;
	esac
	return 0
}

log() {
	echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >>"$LOG" 2>/dev/null
	_max=$(cfg log_max 400)
	_n=$(wc -l <"$LOG" 2>/dev/null | tr -d ' ')
	if is_num "$_n" && [ "$_n" -gt "$_max" ]; then
		tail -n "$_max" "$LOG" >"$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
	fi
}

set_desc() {
	[ -f "$PROPF" ] || return 0
	sed -i "s|^description=.*|description=$1|" "$PROPF" 2>/dev/null
}

# 状态落盘，便于重启后延续（格式 charging | stopped:level | stopped:temp）
save_state() {
	if [ "$state" = "stopped" ]; then
		echo "stopped:${stop_reason}" >"$STATEF" 2>/dev/null
	else
		echo "charging" >"$STATEF" 2>/dev/null
	fi
}

# 是否插着充电器：停充时 usb/online=0，只能看 VBUS
is_plugged() {
	[ "$(rd "$N_USB_ON")" = "1" ] && return 0
	_v=$(rd "$N_VBUS")
	if is_num "$_v" && [ "$_v" -ge 4000000 ] 2>/dev/null; then
		return 0
	fi
	return 1
}

# 当前是否处于「已停充」
is_stopped() {
	[ "$(rd "$N_HOLD")" = "1" ] && return 0
	return 1
}

# ---------------------------------------------------------------- 停 / 充
# 进入停充：先锁住旁路，再触发放电
enter_stop() {
	wr "$N_HOLD" 1 || return 1
	wr "$N_DISCH" 1
	i=0
	while [ $i -lt 10 ]; do
		sleep 1
		if [ "$(rd "$N_USB_ON")" = "0" ]; then
			return 0
		fi
		i=$((i + 1))
	done
	# 旁路本身就已停充，即使放电没触发也算成功（只是电量计不降）
	return 0
}

# 停充期间保持：旁路保持 1，并按需脉冲放电
hold_stop() {
	[ "$(rd "$N_HOLD")" = "1" ] || wr "$N_HOLD" 1
	if [ "$(rd "$N_DISCH")" != "1" ]; then
		wr "$N_DISCH" 1
	fi
}

# 恢复充电：cmd 可能有 ACK 超时，按 3 秒间隔重试
start_charge() {
	_to=$(cfg resume_timeout 30)
	is_num "$_to" || _to=30
	[ "$_to" -lt 12 ] && _to=12

	wr "$N_HOLD" 0
	i=0
	while [ $i -lt "$_to" ]; do
		wr "$N_DISCH" 0
		if [ "$(rd "$N_USB_ON")" = "1" ]; then
			wr "$N_HOLD" 0
			return 0
		fi
		sleep 3
		i=$((i + 3))
	done

	# 兜底：旁路脉冲，强制重新协商
	log "恢复充电超时（${_to}s），执行旁路脉冲重试"
	wr "$N_HOLD" 1
	sleep 2
	wr "$N_HOLD" 0
	i=0
	while [ $i -lt 4 ]; do
		wr "$N_DISCH" 0
		sleep 3
		if [ "$(rd "$N_USB_ON")" = "1" ]; then
			return 0
		fi
		i=$((i + 1))
	done
	return 1
}

# ---------------------------------------------------------------- 启动自检
if [ ! -e "$N_HOLD" ] || [ ! -e "$N_DISCH" ]; then
	log "未找到魅族充电节点（$CHG），本模块不适用于当前机型"
	set_desc "[ 不兼容 ] 未找到 /sys/class/meizu/charger 节点"
	sleep 300
	exit 0
fi

# 单实例保护：避免 service.sh 与手动启动重复跑
if [ -f "$PIDF" ]; then
	_old=$(rd "$PIDF")
	if is_num "$_old" && [ "$_old" != "$$" ] && [ -d "/proc/$_old" ]; then
		_cmd=$(tr '\0' ' ' <"/proc/$_old/cmdline" 2>/dev/null)
		case "$_cmd" in
		*qsc.sh*)
			log "已有实例在运行（pid $_old），本实例退出"
			exit 0
			;;
		esac
	fi
fi
echo "$$" >"$PIDF" 2>/dev/null

# 启动先归零，避免上次遗留状态导致充不进电
wr "$N_HOLD" 0
wr "$N_DISCH" 0

# 状态文件格式：charging | stopped:level | stopped:temp
st=$(rd "$STATEF")
state=${st%%:*}
reason=${st#*:}
[ "$reason" = "$st" ] && reason=""
case "$state" in
stopped | charging) ;;
*) state=charging; reason="" ;;
esac
[ "$state" = "charging" ] && reason=""
echo "${state}${reason:+:$reason}" >"$STATEF" 2>/dev/null
log "服务启动（pid $$），初始状态：${state}${reason:+（$reason）}"

last_desc=""
pulse_tick=0
stop_reason="$reason"
[ "$state" = "stopped" ] && [ -z "$stop_reason" ] && stop_reason=level

# ---------------------------------------------------------------- 主循环
while true; do
	loop=$(cfg loop_interval 5)
	is_num "$loop" || loop=5
	[ "$loop" -lt 1 ] && loop=1

	pulse=$(cfg pulse_interval 8)
	is_num "$pulse" || pulse=8
	[ "$pulse" -lt 5 ] && pulse=5

	cap=$(rd "$N_CAP")
	traw=$(rd "$N_TEMP")

	stop=$(cfg power_stop 80)
	start=$(cfg power_start 40)
	tsw=$(cfg temperature_switch 1)
	tstop=$(cfg temperature_stop 45)
	tstart=$(cfg temperature_start 40)

	is_num "$stop" || stop=80
	is_num "$start" || start=40

	temp=""
	if is_num "$traw"; then
		temp=$((traw / 10))
	fi

	# 区间非法则关闭电量停充（仍可保留温控）
	if [ "$stop" -le "$start" ]; then
		stop=110
	fi

	# ---- 模块总开关 ----
	if [ -f "$MODDIR/off" ] || [ -f "$MODDIR/disable" ]; then
		if [ "$state" = "stopped" ]; then
			start_charge >/dev/null 2>&1
			state=charging
			save_state
			log "模块已关闭，恢复充电"
		fi
		if [ "$last_desc" != "off" ]; then
			set_desc "[ 已关闭 ] 删除模块目录下的 off 文件即可启用"
			last_desc=off
		fi
		sleep "$loop"
		continue
	fi

	# ---- 未插电 ----
	if ! is_plugged; then
		if [ "$state" = "stopped" ]; then
			wr "$N_DISCH" 0
			wr "$N_HOLD" 0
			state=charging
			save_state
			log "充电器已拔出，状态复位"
		fi
		if [ "$last_desc" != "unplug" ]; then
			set_desc "[ 未插电 ] 电量 ${cap}%"
			last_desc=unplug
		fi
		pulse_tick=0
		sleep "$loop"
		continue
	fi

	# ---- 温度保护优先 ----
	if [ "$tsw" = "1" ] && [ -n "$temp" ]; then
		if [ "$state" = "charging" ] && [ "$temp" -ge "$tstop" ]; then
			if enter_stop; then
				state=stopped
				stop_reason=temp
				save_state
				log "温度 ${temp}℃ >= ${tstop}℃，停止充电"
			fi
			sleep "$loop"
			continue
		fi
		# 只有「因温度停充」才由降温恢复；
		# 因电量停充的不能被温度逻辑提前放行，否则两者互相拉扯
		if [ "$state" = "stopped" ] && [ "$stop_reason" = "temp" ] && [ "$temp" -le "$tstart" ]; then
			if start_charge; then
				state=charging
				stop_reason=""
				save_state
				log "温度 ${temp}℃ <= ${tstart}℃，恢复充电"
			fi
			sleep "$loop"
			continue
		fi
	fi

	if [ "$state" = "charging" ]; then
		if [ -n "$cap" ] && [ "$cap" -ge "$stop" ]; then
			if enter_stop; then
				state=stopped
				stop_reason=level
				save_state
				log "电量 ${cap}% >= ${stop}%，停止充电（转电池放电）"
				pulse_tick=0
			fi
		fi
	else
		if [ -n "$cap" ] && [ "$cap" -le "$start" ]; then
			if start_charge; then
				state=charging
				stop_reason=""
				save_state
				log "电量 ${cap}% <= ${start}%，恢复充电"
			fi
		else
			# 停充看护：旁路保持 + 周期脉冲维持真放电
			hold_stop
			pulse_tick=$((pulse_tick + loop))
			if [ "$pulse_tick" -ge "$pulse" ]; then
				pulse_tick=0
				wr "$N_DISCH" 1
			fi
		fi
	fi

	# 统一刷新状态描述
	if [ "$state" = "charging" ]; then
		_d="[ 充电中 ] 电量 ${cap}%，到 ${stop}% 停充"
	else
		_d="[ 停充中 ] 电量 ${cap}%，到 ${start}% 恢复"
	fi
	if [ "$last_desc" != "$_d" ]; then
		set_desc "$_d"
		last_desc="$_d"
		log "状态：${_d}"
	fi

	sleep "$loop"
done
