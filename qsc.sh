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
# 3) 两种控制模式（config.conf 的 bypass_mode）
#    bypass_mode=1  纯旁路直供（默认，Battery Idle Mode）
#      hlos=1 锁死「不充电」，cmd_discharging 始终保持 0
#      -> 充电器直接给主板和热点供电，电池不充不放
#      -> 适合 24 小时插电的热点机，电量稳定停在 power_stop 附近
#    bypass_mode=0  强制放电循环（旧版行为）
#      hlos=1 锁死「不充电」，再每 pulse_interval 秒把 cmd_discharging 置 1
#      -> 手机真的在耗电，可以一路耗到 power_start 再恢复
#
# 4) 停充后 usb/online = 0，所以「是否插着充电器」只能用 VBUS 电压判断
#      （dumpsys battery 的 powered 字段同样会变成 false，不可用）
#
# 5) v1.2.0 新增：自动周期性电量计校准
#      长期停在 50%~55% 会让库仑计漂移，每 calibration_interval_days 天
#      做一次「脉冲放电到 calibration_low -> 充满 100% 饱和保持 -> 回落到
#      power_stop」的三阶段校准，然后写 last_calib_ts 重新计时。
#      校准的放电阶段显式使用 cmd_discharging 脉冲（与 bypass_mode 无关），
#      其余时间仍然严格保持 cmd_discharging=0 的纯旁路直供。
# ==========================================================================

MODDIR=${MODDIR:-${0%/*}}
[ -d "$MODDIR" ] || MODDIR=/data/adb/modules/meizu_charge_control

CONF="$MODDIR/config.conf"
LOG="$MODDIR/log.log"
LOG_TMP="$MODDIR/log.log.tmp"
STATEF="$MODDIR/state"
PROPF="$MODDIR/module.prop"
PIDF="$MODDIR/qsc.pid"
CALIB_TS="$MODDIR/last_calib_ts"
CALIB_FILE="$MODDIR/calib.state"
CALIB_TOP="$MODDIR/calib.topoff"
CALIB_SNOOZE="$MODDIR/calib.snooze"
CALIB_PAUSE="$MODDIR/calib.pause"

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

# cmd_discharging 的写入是同步等固件 ACK，已为 0 时不要再写，避免 -110
ensure_disch_zero() {
	[ "$(rd "$N_DISCH")" = "0" ] && return 0
	wr "$N_DISCH" 0
	return $?
}

is_num() {
	_n=$1
	case "$_n" in
	-) return 1 ;;
	-*) _n=${_n#-} ;;
	esac
	case "$_n" in
	'' | *[!0-9]*) return 1 ;;
	esac
	return 0
}

log() {
	echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >>"$LOG" 2>/dev/null
	# log_max_lines：超过上限时只保留最后 200 行（0 = 不限制）
	_max=$(cfg log_max_lines "")
	[ -z "$_max" ] && _max=$(cfg log_max 500)
	is_num "$_max" || _max=500
	[ "$_max" -le 0 ] && return 0
	_n=$(wc -l <"$LOG" 2>/dev/null | tr -d ' \r')
	if is_num "$_n" && [ "$_n" -gt "$_max" ]; then
		# 默认保留最后 200 行；上限比 200 更小时按上限裁剪
		_keep=200
		[ "$_max" -lt 200 ] && _keep=$_max
		tail -n "$_keep" "$LOG" >"$LOG_TMP" 2>/dev/null && mv -f "$LOG_TMP" "$LOG"
	fi
}

set_desc() {
	[ -f "$PROPF" ] || return 0
	sed -i "s|^description=.*|description=$1|" "$PROPF" 2>/dev/null
}

# 只在文案变化时写 module.prop，减少无谓的 IO
desc_set() {
	[ "$last_desc" = "$1" ] && return 0
	set_desc "$1"
	last_desc="$1"
}

now_ts() {
	_t=$(date +%s 2>/dev/null | tr -d ' \r\n')
	is_num "$_t" || _t=0
	echo "$_t"
}

# 系统时钟是否可信（Android 未同步 NTP 时可能是 1970）
clock_ok() {
	[ "$(now_ts)" -ge 1700000000 ] 2>/dev/null
}

# 单调时钟秒数：校准耗时/饱和计时用它，避免 NTP 校时跳变导致误判
uptime_s() {
	_u=$(cut -d. -f1 /proc/uptime 2>/dev/null | tr -d ' \r\n')
	is_num "$_u" || _u=0
	echo "$_u"
}

# 状态落盘，便于重启后延续（格式 charging | stopped:level | stopped:temp）
save_state() {
	if [ "$state" = "stopped" ]; then
		_new="stopped:${stop_reason}"
	else
		_new="charging"
	fi
	[ "$(rd "$STATEF")" = "$_new" ] && return 0
	echo "$_new" >"$STATEF" 2>/dev/null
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

hold_on() {
	[ "$(rd "$N_HOLD")" = "1" ] || wr "$N_HOLD" 1
}

hold_off() {
	[ "$(rd "$N_HOLD")" = "0" ] || wr "$N_HOLD" 0
}

# 按 pulse_interval 累积，到点写一次 cmd_discharging=1（校准放电 / 旧版模式共用）
pulse_accum() {
	pulse_tick=$((pulse_tick + loop))
	if [ "$pulse_tick" -ge "$pulse" ]; then
		pulse_tick=0
		wr "$N_DISCH" 1
	fi
}

# ---------------------------------------------------------------- 停 / 充
# 进入停充：先锁住旁路；仅旧版模式才触发放电
# 参数：1 = 旁路直供（cmd_discharging 保持 0）；0 = 强制放电
enter_stop() {
	_bypass=$1
	wr "$N_HOLD" 1 || return 1
	if [ "$_bypass" = "1" ]; then
		ensure_disch_zero
	else
		wr "$N_DISCH" 1
	fi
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

# 停充期间保持：旁路保持 1；旁路模式确保放电为 0，旧版模式维持放电
hold_stop() {
	_bypass=$1
	[ "$(rd "$N_HOLD")" = "1" ] || wr "$N_HOLD" 1
	if [ "$_bypass" = "1" ]; then
		ensure_disch_zero
	else
		if [ "$(rd "$N_DISCH")" != "1" ]; then
			wr "$N_DISCH" 1
		fi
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
		# 中途拔线就别再空等 / 别做无意义的旁路脉冲
		is_plugged || return 1
		ensure_disch_zero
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
		is_plugged || return 1
		ensure_disch_zero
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

# 退出清理：无论正常退出还是被 kill，都把两个控制节点清零
_cleaned=0
cleanup() {
	[ "$_cleaned" = "1" ] && return 0
	_cleaned=1
	# 校准中（含高温暂停）退出：留下 6 小时顺延标记，
	# 避免重启后又从阶段 1 重跑
	if [ -n "${calib_phase:-}" ] || [ -f "$CALIB_PAUSE" ]; then
		echo $(( $(now_ts) + 6 * 3600 )) >"$CALIB_SNOOZE" 2>/dev/null
	fi
	ensure_disch_zero
	wr "$N_HOLD" 0
	rm -f "$LOG_TMP" "$CALIB_FILE" "$CALIB_TOP" "$CALIB_PAUSE" 2>/dev/null
	if [ "$(rd "$PIDF")" = "$$" ]; then
		rm -f "$PIDF" 2>/dev/null
	fi
}

# 注意：mksh/bash 的信号 trap 返回后会继续执行主循环，
# 必须显式 exit，否则清理完立刻又被下一轮写回 hlos=1
on_signal() {
	cleanup
	exit 0
}
trap cleanup 0
trap on_signal INT TERM HUP

# 启动先归零，避免上次遗留状态导致充不进电
wr "$N_HOLD" 0
ensure_disch_zero

# 首次安装保护：没有合法的 last_calib_ts 就从现在开始计时，
# 避免刚刷入新版本就立刻触发一次完整校准
_cal_ts=$(rd "$CALIB_TS")
if ! is_num "$_cal_ts" || [ "$_cal_ts" -le 0 ]; then
	# 系统时钟未同步 NTP 前不写（1970 时间戳会让 30 天后判断立刻成立）
	if clock_ok; then
		echo "$(now_ts)" >"$CALIB_TS" 2>/dev/null
	fi
fi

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

mode_name() {
	if [ "$bypass" = "1" ]; then
		echo "旁路直供"
	else
		echo "强制放电"
	fi
}

# ---------------------------------------------------------------- 自动校准
# calib.state 格式：<阶段>:<墙钟开始>:<开机秒开始>:<boot_id>
#   1 = 放电至 calibration_low
#   2 = 充满 100% + 饱和保持（calib.topoff 记录满电时刻）
#   3 = 回落至 power_stop
# 用 boot_id 区分「同一次开机内的服务重启」与「整机重启」：
#   同一次开机 -> 用单调时钟算耗时，NTP 校时不影响；
#   整机重启   -> 退回墙钟计算；时钟不可信则丢弃本次校准。
calib_bootid() {
	_b=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d ' \r\n')
	echo "$_b"
}

calib_load() {
	_c=$(rd "$CALIB_FILE")
	calib_phase=${_c%%:*}
	_r=${_c#*:}
	calib_wall=${_r%%:*}
	_r2=${_r#*:}
	calib_up=${_r2%%:*}
	calib_boot=${_r2#*:}
	[ "$calib_boot" = "$_r2" ] && calib_boot=""
	case "$calib_phase" in
	1 | 2 | 3) ;;
	*) calib_phase="" ;;
	esac
	is_num "$calib_wall" || calib_wall=""
	is_num "$calib_up" || calib_up=""
	[ -z "$calib_phase" ] || [ -n "$calib_wall" ] || calib_phase=""
	if [ -n "$calib_phase" ]; then
		if [ -n "$calib_boot" ] && [ "$calib_boot" = "$(calib_bootid)" ] && [ -n "$calib_up" ]; then
			calib_base=$calib_up
			calib_mono=1
		elif [ -n "$calib_wall" ] && clock_ok; then
			calib_base=$calib_wall
			calib_mono=0
		else
			# 跨重启且时钟不可信：本次校准无法可靠计时，直接丢弃
			rm -f "$CALIB_FILE" "$CALIB_TOP" 2>/dev/null
			calib_phase=""
			calib_mono=""
		fi
	fi
}

calib_set() {
	calib_phase=$1
	# 第二参数为 keep 时沿用阶段 1 的起始时间，否则从现在重新计时
	if [ "$2" != "keep" ]; then
		calib_wall=$(now_ts)
		calib_up=$(uptime_s)
		calib_boot=$(calib_bootid)
		calib_base=$calib_up
		calib_mono=1
	fi
	echo "$calib_phase:$calib_wall:$calib_up:$calib_boot" >"$CALIB_FILE" 2>/dev/null
}

calib_clear() {
	rm -f "$CALIB_FILE" "$CALIB_TOP" "$CALIB_SNOOZE" "$CALIB_PAUSE" 2>/dev/null
	calib_phase=""
	calib_mono=""
}

# 中止校准：清空中间状态，并写 6 小时顺延标记。
# 否则 last_calib_ts 未更新，下一轮循环会立刻从头再来一次校准。
calib_abort() {
	calib_clear
	# 记录到「现在的 6 小时后」，而不是现在，方便 calib_due 直接比较
	echo $(( $(now_ts) + 6 * 3600 )) >"$CALIB_SNOOZE" 2>/dev/null
}

# 高温暂停校准：把阶段进度挪到 calib.pause，温度恢复后原阶段继续。
# 不写 snooze，也不丢弃进度，避免「中止 -> 立刻重跑」和「锁死在高电量」。
calib_pause() {
	if [ -f "$CALIB_FILE" ]; then
		mv -f "$CALIB_FILE" "$CALIB_PAUSE" 2>/dev/null
	fi
	rm -f "$CALIB_TOP" 2>/dev/null
	calib_phase=""
	calib_mono=""
}

# 温度恢复后继续被暂停的校准；返回 0 表示已恢复
calib_resume() {
	[ -f "$CALIB_PAUSE" ] || return 1
	mv -f "$CALIB_PAUSE" "$CALIB_FILE" 2>/dev/null || return 1
	calib_load
	[ -n "$calib_phase" ] || return 1
	return 0
}

# 校准超时：从进入阶段 1 起累计，超时则中止并顺延一个周期
# 用单调时钟（开机秒数）计算，NTP 校时跳变不会误判
calib_elapsed() {
	[ -n "$calib_base" ] || return 1
	if [ "$calib_mono" = "1" ]; then
		_now=$(uptime_s)
	else
		_now=$(now_ts)
	fi
	[ "$_now" -ge "$calib_base" ] || return 1
	echo $((_now - calib_base))
}

calib_expired() {
	_to_h=$(cfg calibration_timeout_hours 18)
	is_num "$_to_h" || _to_h=18
	[ "$_to_h" -le 0 ] && return 1
	_el=$(calib_elapsed) || return 1
	[ "$_el" -ge $((_to_h * 3600)) ]
}

# 当前是否到点该启动校准（仅判断，不改状态）
calib_due() {
	[ "$calib_on" = "1" ] || return 1
	[ -n "$cap" ] || return 1
	# 系统时钟不可信时绝不启动校准（否则 1970 时间戳会导致误判）
	clock_ok || return 1
	# 已有被高温暂停的校准：等它恢复，不要另起一次新的
	[ -f "$CALIB_PAUSE" ] && return 1
	_days=$(cfg calibration_interval_days 30)
	is_num "$_days" || _days=30
	[ "$_days" -lt 1 ] && return 1
	# 上次因高温/拔线/超时中止时写的顺延标记
	_sn=$(rd "$CALIB_SNOOZE")
	if is_num "$_sn" && [ "$_sn" -gt "$(now_ts)" ]; then
		return 1
	fi
	_last=$(rd "$CALIB_TS")
	if ! is_num "$_last" || [ "$_last" -le 0 ]; then
		# 时钟刚同步好、还没有基准时间：从当前时刻开始计时
		echo "$(now_ts)" >"$CALIB_TS" 2>/dev/null
		return 1
	fi
	_now=$(now_ts)
	[ $((_now - _last)) -ge $((_days * 86400)) ] || return 1
	_hour=$(cfg calibration_hour 2)
	is_num "$_hour" || _hour=2
	if [ "$_hour" -ge 0 ]; then
		# 循环去掉前导 0：mksh 的 test 不认 "08"/"002" 这类八进制样式
		while :; do
			case "$_hour" in
			0?*) _hour=${_hour#0} ;;
			*) break ;;
			esac
		done
		[ -z "$_hour" ] && _hour=0
		_h=$(date +%H 2>/dev/null | tr -d ' \r\n')
		is_num "$_h" || return 1
		while :; do
			case "$_h" in
			0?*) _h=${_h#0} ;;
			*) break ;;
			esac
		done
		[ -z "$_h" ] && _h=0
		[ "$_h" -ge "$_hour" ] || return 1
	fi
	return 0
}

# 停充保持：旁路模式只维持 hlos=1；旧版模式额外维持放电脉冲
hold_and_pulse() {
	hold_stop "$bypass"
	if [ "$bypass" = "1" ]; then
		pulse_tick=0
		return 0
	fi
	pulse_tick=$((pulse_tick + loop))
	if [ "$pulse_tick" -ge "$pulse" ]; then
		pulse_tick=0
		wr "$N_DISCH" 1
	fi
}

# 温控停充：只停充、不放电（高温下强制放电会继续升温）
hold_temp_stop() {
	hold_on
	ensure_disch_zero
	pulse_tick=0
}

refresh_desc() {
	if [ -n "$temp" ]; then
		_t="${temp}℃"
	else
		_t="温度读取失败"
	fi
	if [ -n "$calib_phase" ]; then
		case "$calib_phase" in
		1) _d="[ 自动校准 1/3: 放电至${clow}% ] 当前 ${cap}%" ;;
		2) _d="[ 自动校准 2/3: 充满100%饱和中 ] 当前 ${cap}%" ;;
		3) _d="[ 自动校准 3/3: 回落至${stop}% ] 当前 ${cap}%" ;;
		esac
		desc_set "$_d"
		return 0
	fi
	if [ "$state" = "charging" ]; then
		if [ "$bypass" = "1" ]; then
			_d="[ 充电中 ] 电量 ${cap}%，到 ${stop}% 转旁路直供"
		else
			_d="[ 充电中 ] 电量 ${cap}%，到 ${stop}% 停充"
		fi
	elif [ "$bypass" = "1" ]; then
		if [ "$stop_reason" = "temp" ]; then
			_d="[ 温控旁路停充 ] 电量 ${cap}%（${_t}），降到 ${tstart}℃ 恢复"
		else
			_d="[ 旁路直供中 (${cap}%) ] 电池不充不放，<= ${start}% 补电"
		fi
	else
		if [ "$stop_reason" = "temp" ]; then
			_d="[ 温控停充中 ] 电量 ${cap}%（${_t}），降到 ${tstart}℃ 恢复"
		else
			_d="[ 停充中 ] 电量 ${cap}%，到 ${start}% 恢复"
		fi
	fi
	if [ "$last_desc" != "$_d" ]; then
		set_desc "$_d"
		last_desc="$_d"
	fi
}

# ---------------------------------------------------------------- 主循环
while true; do
	loop=$(cfg loop_interval 5)
	is_num "$loop" || loop=5
	[ "$loop" -lt 1 ] && loop=1

	pulse=$(cfg pulse_interval 8)
	is_num "$pulse" || pulse=8
	[ "$pulse" -lt 5 ] && pulse=5

	bypass=$(cfg bypass_mode 1)
	case "$bypass" in
	0 | 1) ;;
	*) bypass=1 ;;
	esac

	cap=$(rd "$N_CAP")
	is_num "$cap" || cap=""
	traw=$(rd "$N_TEMP")

	stop=$(cfg power_stop 55)
	start=$(cfg power_start 50)
	tsw=$(cfg temperature_switch 1)
	tstop=$(cfg temperature_stop 45)
	tstart=$(cfg temperature_start 37)

	is_num "$stop" || stop=55
	is_num "$start" || start=50
	is_num "$tstop" || tstop=45
	is_num "$tstart" || tstart=37

	# 恢复温度必须低于停充温度，否则会停充/恢复反复抖动
	if [ "$tstart" -ge "$tstop" ]; then
		tstart=$((tstop - 5))
	fi

	temp=""
	if is_num "$traw"; then
		temp=$((traw / 10))
	fi

	# 区间非法则关闭电量停充（仍可保留温控）
	if [ "$stop" -le "$start" ]; then
		stop=110
	fi

	# 校准参数
	calib_on=$(cfg calibration_switch 1)
	case "$calib_on" in
	1) ;;
	*) calib_on=0 ;;
	esac
	clow=$(cfg calibration_low 30)
	is_num "$clow" || clow=30
	[ "$clow" -lt 5 ] && clow=5
	[ "$clow" -ge "$stop" ] && clow=$((start - 5))
	[ "$clow" -lt 5 ] && clow=5

	calib_load

	# 校准开关关闭：无论进行中还是高温暂停中，立即丢弃，不再恢复
	if [ "$calib_on" != "1" ]; then
		if [ -n "$calib_phase" ]; then
			calib_abort
			log "自动校准已关闭，中止进行中的校准"
		fi
		if [ -f "$CALIB_PAUSE" ]; then
			calib_clear
			log "自动校准已关闭，丢弃已暂停的校准"
		fi
	fi

	# ---- 模块总开关 ----
	if [ -f "$MODDIR/off" ] || [ -f "$MODDIR/disable" ]; then
		if [ -n "$calib_phase" ] || [ -f "$CALIB_PAUSE" ]; then
			calib_clear
			log "模块已关闭，中止进行中的校准"
		fi
		if [ "$state" = "stopped" ] || [ "$(rd "$N_HOLD")" != "0" ] || [ "$(rd "$N_DISCH")" != "0" ]; then
			# 未插电时不必等 usb/online 重新上线，直接清零即可
			if is_plugged; then
				start_charge >/dev/null 2>&1
			fi
			ensure_disch_zero
			wr "$N_HOLD" 0
			state=charging
			stop_reason=""
			save_state
			log "模块已关闭，恢复充电并清零控制节点"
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
		if [ -n "$calib_phase" ] || [ -f "$CALIB_PAUSE" ]; then
			calib_abort
			log "校准期间充电器被拔出，中止校准"
		fi
		if [ "$state" = "stopped" ] || [ "$(rd "$N_HOLD")" != "0" ] || [ "$(rd "$N_DISCH")" != "0" ]; then
			ensure_disch_zero
			wr "$N_HOLD" 0
			state=charging
			stop_reason=""
			save_state
			log "充电器已拔出，恢复充电并清零控制节点"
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
	# 温控被关闭后，遗留的温控停充状态降级为电量停充，避免状态卡死
	if [ "$tsw" != "1" ] && [ "$stop_reason" = "temp" ]; then
		stop_reason=level
		save_state
		log "温控已关闭，温控停充状态转为电量停充"
	fi

	# 温控停充期间温度读不到：按「仍处于高温」处理，只维持停充不放电
	if [ "$state" = "stopped" ] && [ "$stop_reason" = "temp" ] && [ "$tsw" = "1" ] && [ -z "$temp" ]; then
		hold_temp_stop
		refresh_desc
		sleep "$loop"
		continue
	fi

	# 校准期间温度读不到：无法判断是否过热，暂停校准并停充等温度恢复
	if [ -n "$calib_phase" ] && [ "$tsw" = "1" ] && [ -z "$temp" ]; then
		calib_pause
		hold_temp_stop
		state=stopped
		stop_reason=temp
		save_state
		log "校准期间温度读取失败，暂停校准并进入温控停充"
		refresh_desc
		sleep "$loop"
		continue
	fi

	if [ "$tsw" = "1" ] && [ -n "$temp" ]; then
		# 高温：最高优先级，无论电量多少立即进入停充
		if [ "$temp" -ge "$tstop" ]; then
			if [ -n "$calib_phase" ]; then
				calib_pause
				log "校准期间温度 ${temp}℃ >= ${tstop}℃，暂停校准"
			fi
			if [ "$state" = "charging" ]; then
				hold_temp_stop
				state=stopped
				stop_reason=temp
				save_state
				log "温度 ${temp}℃ >= ${tstop}℃，进入温控旁路停充"
			else
				if [ "$stop_reason" != "temp" ]; then
					stop_reason=temp
					save_state
					log "温度 ${temp}℃ >= ${tstop}℃，切换为温控停充"
				fi
				hold_temp_stop
			fi
			refresh_desc
			sleep "$loop"
			continue
		fi

		# 因温度停充：未降到 temperature_start 之前绝不恢复
		if [ "$state" = "stopped" ] && [ "$stop_reason" = "temp" ]; then
			if [ "$temp" -gt "$tstart" ]; then
				hold_temp_stop
				refresh_desc
				sleep "$loop"
				continue
			fi
			if [ -n "$cap" ] && [ "$cap" -ge "$stop" ]; then
				# 已降温但电量仍在停充线以上，转为电量停充继续旁路；
				stop_reason=level
				save_state
				log "温度 ${temp}℃ 已降至 ${tstart}℃，电量 ${cap}% >= ${stop}%，保持停充"
				hold_and_pulse
			elif start_charge; then
				state=charging
				stop_reason=""
				pulse_tick=0
				save_state
				log "温度 ${temp}℃ 已降至 ${tstart}℃，电量 ${cap}%，恢复充电"
			fi
			refresh_desc
			sleep "$loop"
			continue
		fi
	fi

	# ---- 自动校准 ----
	# 三阶段：1 放电至 calibration_low -> 2 充满并饱和保持 -> 3 回落至 power_stop
	# 校准的放电阶段显式使用 cmd_discharging 脉冲，与 bypass_mode 无关
	if [ -n "$calib_phase" ] && calib_expired; then
		calib_abort
		echo "$(now_ts)" >"$CALIB_TS" 2>/dev/null
		ensure_disch_zero
		wr "$N_HOLD" 1
		state=stopped
		stop_reason=level
		save_state
		log "校准超过 ${_to_h} 小时仍未完成，强制中止并顺延下一次校准"
		refresh_desc
		sleep "$loop"
		continue
	fi

	if [ -n "$calib_phase" ]; then
		case "$calib_phase" in
		1)
			# 放电至下限：hlos=1 锁死不充，按 pulse_interval 脉冲放电
			state=stopped
			stop_reason=level
			if [ -n "$cap" ] && [ "$cap" -le "$clow" ]; then
				calib_set 2 keep
				rm -f "$CALIB_TOP" 2>/dev/null
				start_charge >/dev/null 2>&1
				ensure_disch_zero
				state=charging
				stop_reason=""
				save_state
				log "校准 1/3 完成：电量 ${cap}% <= ${clow}%，开始充满"
			else
				hold_on
				pulse_accum
			fi
			;;
		2)
			# 充满 100% 后继续饱和充电 calibration_topoff_mins 分钟
			state=charging
			stop_reason=""
			ensure_disch_zero
			hold_off
			_top=$(rd "$CALIB_TOP")
			if [ -n "$cap" ] && [ "$cap" -ge 100 ]; then
				_top_up=${_top%%:*}
				_top_boot=${_top#*:}
				is_num "$_top_up" || _top_up=""
				# 重启过（boot_id 不同）意味着计时不可靠，重新计
				if [ -z "$_top_up" ] || [ "$_top_boot" = "$_top" ] || [ "$_top_boot" != "$(calib_bootid)" ]; then
					# 饱和计时用开机秒数，NTP 校时跳变不会影响
					echo "$(uptime_s):$(calib_bootid)" >"$CALIB_TOP" 2>/dev/null
					log "校准 2/3：已充满 100%，饱和保持开始"
				else
					_mins=$(cfg calibration_topoff_mins 15)
					is_num "$_mins" || _mins=15
					[ "$_mins" -lt 0 ] && _mins=0
					_now_up=$(uptime_s)
					if [ "$_now_up" -ge "$_top_up" ] && [ $((_now_up - _top_up)) -ge $((_mins * 60)) ]; then
						calib_set 3 keep
						log "校准 2/3 完成：饱和保持 ${_mins} 分钟，开始回落"
					fi
				fi
			elif [ -n "$_top" ] && [ -n "$cap" ]; then
				# 电量读数正常且确实掉到 100% 以下才重新计时；
				# 节点瞬时读空（cap 为空）不能把饱和计时清掉
				rm -f "$CALIB_TOP" 2>/dev/null
			fi
			save_state
			;;
		3)
			# 回落到 power_stop，避免长期 100% 高压
			state=stopped
			stop_reason=level
			if [ -n "$cap" ] && [ "$cap" -le "$stop" ]; then
				calib_clear
				echo "$(now_ts)" >"$CALIB_TS" 2>/dev/null
				ensure_disch_zero
				wr "$N_HOLD" 1
				state=stopped
				stop_reason=level
				save_state
				_cdays=$(cfg calibration_interval_days 30)
				is_num "$_cdays" || _cdays=30
				log "校准 3/3 完成：电量回落至 ${cap}%，恢复旁路直供，下次校准 ${_cdays} 天后"
			else
				hold_on
				pulse_accum
			fi
			;;
		esac
		refresh_desc
		sleep "$loop"
		continue
	fi

	# 到点则启动校准（仅插电、有电量读数时）
	if calib_due; then
		calib_set 1
		log "到达校准周期，开始自动校准：放电至 ${clow}%"
		hold_on
		pulse_tick=0
		refresh_desc
		sleep "$loop"
		continue
	fi

	# ---- 电量控制 ----
	# 恢复补电只要求「未处于高温保护区间」：
	# temperature_start 是「因温度停充」的恢复线，不能拿来当补电门槛，
	# 否则热点机常态 38-41℃ 永远降不到 37℃，会一直卡在 power_start 不补电。
	temp_ok=0
	if [ "$tsw" != "1" ] || [ -z "$temp" ] || [ "$temp" -lt "$tstop" ]; then
		temp_ok=1
	fi

	# 高温暂停的校准：温度恢复后从原阶段继续，避免 80% 电量长期锁死
	if [ "$calib_on" = "1" ] && { [ "$tsw" != "1" ] || [ -n "$temp" ]; }; then
		if calib_resume; then
			log "温度恢复，继续已暂停的自动校准（阶段 ${calib_phase}）"
			refresh_desc
			sleep "$loop"
			continue
		fi
	fi

	if [ "$state" = "charging" ]; then
		if [ -n "$cap" ] && [ "$cap" -ge "$stop" ]; then
			if enter_stop "$bypass"; then
				state=stopped
				stop_reason=level
				pulse_tick=0
				save_state
				log "电量 ${cap}% >= ${stop}%，进入$(mode_name)停充"
			fi
		fi
	else
		if [ "$temp_ok" = "1" ] && [ -n "$cap" ] && [ "$cap" -le "$start" ]; then
			if start_charge; then
				state=charging
				stop_reason=""
				pulse_tick=0
				save_state
				log "电量 ${cap}% <= ${start}%，恢复充电"
			fi
		else
			# 停充看护：旁路模式只保持 hlos=1，旧版模式维持放电脉冲
			hold_and_pulse
		fi
	fi

	refresh_desc

	sleep "$loop"
done
