#!/bin/sh
# ==========================================================================
# 离线 sysfs 模拟回归测试（不连接手机、不执行 adb）
#
# 用法：sh tests/offline_regression.sh <仓库根目录>
#
# 原理：把 qsc.sh 里的 /sys/class/... 路径替换成临时目录，用后台进程模拟
# 内核行为（hlos_chg_disable=1 时 usb/online 变 0），并用 0.05s 的 sleep
# 垫片把 18 小时/30 天的逻辑压缩到秒级。时间相关的分支通过直接写
# last_calib_ts / calib.state / calib.topoff 来构造。
# ==========================================================================
set -u
REPO=${1:-$(cd "$(dirname "$0")/.." && pwd)}
REAL_SLEEP=/usr/bin/sleep
[ -x "$REAL_SLEEP" ] || REAL_SLEEP=/bin/sleep

T=$(mktemp -d /tmp/mcc_test.XXXXXX)
BIN="$T/bin"
SYS="$T/sys"
MOD="$T/mod"
mkdir -p "$BIN" "$SYS/power_supply/battery" "$SYS/power_supply/usb" "$SYS/meizu/charger" "$MOD"

cat >"$BIN/sleep" <<'EOF'
#!/bin/sh
exec /usr/bin/sleep 0.05
EOF
chmod +x "$BIN/sleep"
export PATH="$BIN:$PATH"

echo 5000000 >"$T/cable"

# 内核模拟：hlos=1 时 usb/online 变 0（停充后只能靠 VBUS 判断插线）
(
  while :; do
    cable=$(cat "$T/cable" 2>/dev/null)
    hlos=$(cat "$SYS/meizu/charger/hlos_chg_disable" 2>/dev/null | tr -d '\r\n ')
    if [ "$cable" = "1" ]; then
      echo 5000000 >"$SYS/power_supply/usb/voltage_now"
      if [ "$hlos" = "1" ]; then echo 0 >"$SYS/power_supply/usb/online"; else echo 1 >"$SYS/power_supply/usb/online"; fi
    else
      echo 0 >"$SYS/power_supply/usb/voltage_now"
      echo 0 >"$SYS/power_supply/usb/online"
    fi
    /usr/bin/sleep 0.03
  done
) &
EMU=$!

echo 0 >"$SYS/meizu/charger/hlos_chg_disable"
echo 0 >"$SYS/meizu/charger/cmd_discharging"
echo 54 >"$SYS/power_supply/battery/capacity"
echo 350 >"$SYS/power_supply/battery/temp"
echo 1 >"$T/cable"

cp "$REPO/config.conf" "$REPO/module.prop" "$MOD/"
sed -e "s|/sys/class/power_supply|$SYS/power_supply|g" \
    -e "s|/sys/class/meizu/charger|$SYS/meizu/charger|g" \
    -e 's|echo "$2" > "$1" 2>/dev/null|echo "$1=$2" >>"$MODDIR/writes.log"; echo "$2" > "$1" 2>/dev/null|' \
    "$REPO/qsc.sh" >"$MOD/qsc_mock.sh"
chmod +x "$MOD/qsc_mock.sh"

PASS=0
FAIL=0
check() {
  if eval "$2"; then
    PASS=$((PASS + 1)); echo "PASS: $1"
  else
    FAIL=$((FAIL + 1)); echo "FAIL: $1  [detail: $3]"
  fi
}

# 轮询版：条件在每轮内部重新求值（可包含 $(...) 命令替换）
check_wait() {
  _t=$1
  i=0
  while [ $i -lt 160 ]; do
    if eval "$2"; then
      PASS=$((PASS + 1)); echo "PASS: $_t"
      return 0
    fi
    $REAL_SLEEP 0.05
    i=$((i + 1))
  done
  FAIL=$((FAIL + 1)); echo "FAIL: $_t  [detail: $3]"
  return 1
}
rd() { cat "$1" 2>/dev/null | tr -d '\r\n '; }
hlos() { rd "$SYS/meizu/charger/hlos_chg_disable"; }
cmdv() { rd "$SYS/meizu/charger/cmd_discharging"; }
desc() { grep '^description=' "$MOD/module.prop" | sed 's/^description=//'; }
st() { rd "$MOD/state"; }
cap() { echo "$1" >"$SYS/power_supply/battery/capacity"; }
tmp() { echo "$1" >"$SYS/power_supply/battery/temp"; }
cable() { echo "$1" >"$T/cable"; }
wait_t() { $REAL_SLEEP "$1"; }
# 等到某个条件成立（最多 6 秒），用于消除调度抖动
wait_until() {
  i=0
  while [ $i -lt 120 ]; do
    eval "$1" && return 0
    wait_t 0.05
    i=$((i + 1))
  done
  return 1
}

echo "== start =="
MODDIR="$MOD" /bin/sh "$MOD/qsc_mock.sh" &
QPID=$!
wait_t 1.2

check "T0 charging at 54%" '[ "$(hlos)" = "0" ] && [ "$(cmdv)" = "0" ] && [ "$(st)" = "charging" ]' "hlos=$(hlos) cmd=$(cmdv) state=$(st) desc=$(desc)"
check "T0 desc charging" 'echo "$(desc)" | grep -q "充电中"' "$(desc)"
check "T0 first-run protection wrote last_calib_ts" '[ -n "$(rd "$MOD/last_calib_ts")" ]' "$(cat "$MOD/last_calib_ts" 2>/dev/null)"

cap 55
check_wait "T1 55% enters bypass: hlos=1" '[ "$(hlos)" = "1" ]' "hlos=$(hlos) state=$(st) desc=$(desc)"
check "T1 bypass keeps cmd_discharging=0" '[ "$(cmdv)" = "0" ]' "cmd=$(cmdv)"
check_wait "T1 desc says bypass" 'echo "$(desc)" | grep -q "旁路直供中 (55%)"' "$(desc)"
wait_t 1.0
N1=$(wc -l <"$MOD/log.log" 2>/dev/null | tr -d ' ')
wait_t 2
N2=$(wc -l <"$MOD/log.log" 2>/dev/null | tr -d ' ')
check "T2 steady bypass does not spam log" '[ "$N1" = "$N2" ]' "before=$N1 after=$N2"

cable 0
wait_t 1.0
check_wait "T3 unplug resets nodes" '[ "$(hlos)" = "0" ] && [ "$(cmdv)" = "0" ] && [ "$(st)" = "charging" ]' "hlos=$(hlos) cmd=$(cmdv) state=$(st)"
check_wait "T3 desc unplugged" 'echo "$(desc)" | grep -q "未插电"' "$(desc)"

cap 49
cable 1
wait_t 2.4
check_wait "T4 replug 49% resumes charging" '[ "$(hlos)" = "0" ] && [ "$(st)" = "charging" ]' "hlos=$(hlos) state=$(st) desc=$(desc)"

cap 56
wait_t 1.2
check_wait "T5 56% enters level bypass" '[ "$(hlos)" = "1" ] && [ "$(st)" = "stopped:level" ]' "hlos=$(hlos) state=$(st)"

tmp 460
check_wait "T6 46C forces temp stop" '[ "$(hlos)" = "1" ] && [ "$(st)" = "stopped:temp" ]' "hlos=$(hlos) state=$(st) desc=$(desc)"
check "T6 temp stop keeps cmd_discharging=0" '[ "$(cmdv)" = "0" ]' "cmd=$(cmdv)"
check_wait "T6 desc temp bypass" 'echo "$(desc)" | grep -q 温控旁路停充' "$(desc)"

cap 45
tmp 400
wait_t 1.2
check "T7 40C + 45% must NOT resume (temp hysteresis)" '[ "$(hlos)" = "1" ]' "hlos=$(hlos) state=$(st) desc=$(desc)"

tmp 370
wait_t 1.4
check_wait "T8 37C + 45% resumes charging" '[ "$(hlos)" = "0" ] && [ "$(st)" = "charging" ]' "hlos=$(hlos) state=$(st) desc=$(desc)"

tmp 460
check_wait "T9 high temp stops even at 45%" '[ "$(hlos)" = "1" ] && [ "$(st)" = "stopped:temp" ]' "hlos=$(hlos) state=$(st)"

tmp 370
wait_t 1.4
check_wait "T10 cool down resumes at 45%" '[ "$(hlos)" = "0" ]' "hlos=$(hlos) state=$(st)"

cap 60
check_wait "T11 60% bypass before kill" '[ "$(hlos)" = "1" ] && [ "$(st)" = "stopped:level" ]' "hlos=$(hlos) state=$(st)"

cable 0
wait_t 1.0
cap 60
cable 1
wait_t 1.4
touch "$MOD/off"
cable 0
wait_t 1.0
check "T12b off while unplugged zeroes nodes immediately" '[ "$(hlos)" = "0" ] && [ "$(cmdv)" = "0" ]' "hlos=$(hlos) cmd=$(cmdv) desc=$(desc)"
cable 1
wait_t 1.2
check "T12c replug after off stays off" '[ "$(hlos)" = "0" ]' "hlos=$(hlos) desc=$(desc)"
wait_t 1.0
check "T12 off file zeroes nodes" '[ "$(hlos)" = "0" ] && [ "$(cmdv)" = "0" ]' "hlos=$(hlos) cmd=$(cmdv)"
check "T12 desc off" 'echo "$(desc)" | grep -q "已关闭"' "$(desc)"
rm -f "$MOD/off"

wait_t 0.8
cap 55
wait_t 1.2
check_wait "T13 re-enable after off enters bypass" '[ "$(hlos)" = "1" ]' "hlos=$(hlos) state=$(st) desc=$(desc)"

cap 50
tmp 400
check_wait "T16 50% at 40C resumes (40C is below temp_stop)" '[ "$(hlos)" = "0" ] && [ "$(st)" = "charging" ]' "hlos=$(hlos) state=$(st) desc=$(desc)"

cap 45
tmp 460
wait_t 1.4
check_wait "T17 45% at 46C temp stop wins" '[ "$(hlos)" = "1" ] && [ "$(st)" = "stopped:temp" ]' "hlos=$(hlos) state=$(st)"

tmp 400
wait_t 1.4
check "T18 40C after temp stop must NOT resume (37C hysteresis)" '[ "$(hlos)" = "1" ] && [ "$(st)" = "stopped:temp" ]' "hlos=$(hlos) state=$(st)"

tmp 370
wait_t 1.4
check_wait "T19 37C after temp stop resumes" '[ "$(hlos)" = "0" ] && [ "$(st)" = "charging" ]' "hlos=$(hlos) state=$(st)"

cap 45
tmp 460
wait_t 1.4
sed -i 's/^temperature_switch=.*/temperature_switch=0/' "$MOD/config.conf"
wait_t 1.6
check_wait "T20 temp_switch=0 downgrades temp stop and resumes" '[ "$(hlos)" = "0" ] && [ "$(st)" = "charging" ]' "hlos=$(hlos) state=$(st) desc=$(desc)"
sed -i 's/^temperature_switch=.*/temperature_switch=1/' "$MOD/config.conf"

cap 55
tmp 350
wait_t 1.4
check_wait "T21 back to bypass before exit" '[ "$(hlos)" = "1" ]' "hlos=$(hlos) state=$(st)"

echo "== temp read failure safety =="
tmp 370
wait_t 1.2
cap 45
tmp 460
wait_t 1.4
check_wait "F0 temp stop active at 46C, 45%" '[ "$(hlos)" = "1" ] && [ "$(st)" = "stopped:temp" ]' "hlos=$(hlos) state=$(st)"
rm -f "$SYS/power_supply/battery/temp"
wait_t 1.6
check "F1 temp node unreadable must NOT resume charge" '[ "$(hlos)" = "1" ] && [ "$(st)" = "stopped:temp" ]' "hlos=$(hlos) state=$(st) desc=$(desc)"
check "F1 desc reports temp read failure" 'echo "$(desc)" | grep -q "温度读取失败"' "$(desc)"
tmp 370
wait_t 1.6
check_wait "F2 temp back to 37C resumes after recovery" '[ "$(hlos)" = "0" ]' "hlos=$(hlos) state=$(st) desc=$(desc)"

kill -TERM "$QPID" 2>/dev/null
wait_t 0.8
kill -0 "$QPID" 2>/dev/null && kill -KILL "$QPID" 2>/dev/null
check "T14 SIGTERM cleanup zeroes nodes" '[ "$(hlos)" = "0" ] && [ "$(cmdv)" = "0" ]' "hlos=$(hlos) cmd=$(cmdv)"
check "T15 bypass never wrote cmd_discharging=1" '! grep -q "cmd_discharging=1" "$MOD/writes.log" 2>/dev/null' "$(grep 'cmd_discharging=' "$MOD/writes.log" 2>/dev/null | head -5)"

echo "== legacy bypass_mode=0 =="
sed -i 's/^bypass_mode=.*/bypass_mode=0/' "$MOD/config.conf"
: >"$MOD/writes.log"
cable 1
cap 60
tmp 350
MODDIR="$MOD" /bin/sh "$MOD/qsc_mock.sh" &
QPID2=$!
wait_t 2.0
check "L1 legacy keeps hlos=1 and pulses cmd=1" '[ "$(hlos)" = "1" ] && [ "$(cmdv)" = "1" ]' "hlos=$(hlos) cmd=$(cmdv) state=$(st)"
check "L2 legacy did write cmd_discharging=1" 'grep -q "cmd_discharging=1" "$MOD/writes.log"' "$(grep 'cmd_discharging=' "$MOD/writes.log" | head -5)"

kill -TERM "$QPID2" 2>/dev/null
wait_t 0.8
kill -0 "$QPID2" 2>/dev/null && kill -KILL "$QPID2" 2>/dev/null
check "L3 legacy cleanup zeroes nodes" '[ "$(hlos)" = "0" ] && [ "$(cmdv)" = "0" ]' "hlos=$(hlos) cmd=$(cmdv)"
sed -i 's/^bypass_mode=.*/bypass_mode=1/' "$MOD/config.conf"

# ---------------------------------------------------------------------------
echo "== auto calibration =="
NOW=$(date +%s)
HOUR=$(date +%H | sed 's/^0//'); [ -z "$HOUR" ] && HOUR=0
NEXT_HOUR=$(( (HOUR + 1) % 24 ))

cap 55
tmp 350
cable 1
: >"$MOD/writes.log"
rm -f "$MOD/calib.state" "$MOD/calib.topoff"

# C1：未到期（last_calib_ts = 现在）不得触发
echo "$NOW" >"$MOD/last_calib_ts"
sed -i 's/^calibration_hour=.*/calibration_hour=-1/' "$MOD/config.conf"
MODDIR="$MOD" /bin/sh "$MOD/qsc_mock.sh" &
CPID=$!
wait_t 1.6
check "C1 not due: no calibration, stays bypass" '[ -z "$(rd "$MOD/calib.state")" ] && [ "$(hlos)" = "1" ]' "calib=$(rd "$MOD/calib.state") hlos=$(hlos) desc=$(desc)"
check "C1 desc normal bypass" 'echo "$(desc)" | grep -q "旁路直供中"' "$(desc)"

# C2：到期但未到 calibration_hour，不得触发
echo $((NOW - 40 * 86400)) >"$MOD/last_calib_ts"
sed -i "s/^calibration_hour=.*/calibration_hour=$NEXT_HOUR/" "$MOD/config.conf"
wait_t 1.4
check "C2 due but hour not reached: no calibration" '[ -z "$(rd "$MOD/calib.state")" ]' "calib=$(rd "$MOD/calib.state") hour=$HOUR next=$NEXT_HOUR desc=$(desc)"

# C3：到达 calibration_hour，启动阶段 1
sed -i "s/^calibration_hour=.*/calibration_hour=$HOUR/" "$MOD/config.conf"
check_wait "C3 due + hour reached: phase 1 starts" 'echo "$(rd "$MOD/calib.state")" | grep -q "^1:"' "calib=$(rd "$MOD/calib.state") desc=$(desc)"
check_wait "C3 hlos=1 and cmd_discharging pulses to 1" '[ "$(hlos)" = "1" ] && [ "$(cmdv)" = "1" ]' "hlos=$(hlos) cmd=$(cmdv)"
check_wait "C3 desc shows stage 1/3" 'echo "$(desc)" | grep -q "自动校准 1/3"' "$(desc)"
check "C3 cmd_discharging=1 only from calibration pulse" 'grep -q "cmd_discharging=1" "$MOD/writes.log"' "$(grep -c 'cmd_discharging=1' "$MOD/writes.log")"

# C4：放电到 30%，转阶段 2（充满）
cap 30
check_wait "C4 phase1 done at 30% -> phase 2" 'echo "$(rd "$MOD/calib.state")" | grep -q "^2:"' "calib=$(rd "$MOD/calib.state") desc=$(desc)"
check_wait "C4 phase2 restores charging (hlos=0, cmd=0)" '[ "$(hlos)" = "0" ] && [ "$(cmdv)" = "0" ]' "hlos=$(hlos) cmd=$(cmdv)"

# C5：充满 100%，开始饱和保持
cap 100
check_wait "C5 100% starts topoff" '[ -n "$(rd "$MOD/calib.topoff")" ]' "topoff=$(rd "$MOD/calib.topoff") desc=$(desc)"
check "C5 desc shows stage 2/3" 'echo "$(desc)" | grep -q "自动校准 2/3"' "$(desc)"

# C6：饱和时间到，转阶段 3
UP=$(cut -d. -f1 /proc/uptime)
BOOTID=$(cat /proc/sys/kernel/random/boot_id)
echo "$((UP - 3600)):$BOOTID" >"$MOD/calib.topoff"
check_wait "C6 topoff elapsed -> phase 3" 'echo "$(rd "$MOD/calib.state")" | grep -q "^3:"' "calib=$(rd "$MOD/calib.state") desc=$(desc)"
check_wait "C6 phase3 discharges again (hlos=1)" '[ "$(hlos)" = "1" ]' "hlos=$(hlos) cmd=$(cmdv)"
check_wait "C6 desc shows stage 3/3" 'echo "$(desc)" | grep -q "自动校准 3/3"' "$(desc)"

# C7：回落到 55%，校准完成，恢复纯旁路
cap 55
check_wait "C7 reached 55%: calibration cleared" '[ -z "$(rd "$MOD/calib.state")" ]' "calib=$(rd "$MOD/calib.state") desc=$(desc)"
check_wait "C7 back to bypass hlos=1 cmd=0" '[ "$(hlos)" = "1" ] && [ "$(cmdv)" = "0" ]' "hlos=$(hlos) cmd=$(cmdv)"
check "C7 last_calib_ts updated to now" '[ $(( $(rd "$MOD/last_calib_ts") - NOW )) -ge 0 ]' "$(rd "$MOD/last_calib_ts") vs $NOW"
check_wait "C7 desc back to normal bypass" 'echo "$(desc)" | grep -q "旁路直供中"' "$(desc)"
check "C7 calib files removed" '[ ! -f "$MOD/calib.topoff" ] && [ ! -f "$MOD/calib.state" ]' "topoff=$(rd "$MOD/calib.topoff") statetxt=$(rd "$MOD/calib.state")"

# C8：校准期间 45℃ 高温保护
rm -f "$MOD/calib.snooze"
echo "$(( $(date +%s) - 40 * 86400 ))" >"$MOD/last_calib_ts"
cap 55
tmp 350
check_wait "C8 calibration restarts" 'echo "$(rd "$MOD/calib.state")" | grep -q "^1:"' "calib=$(rd "$MOD/calib.state")"
tmp 460
check_wait "C8 high temp aborts calibration" '[ -z "$(rd "$MOD/calib.state")" ]' "calib=$(rd "$MOD/calib.state")"
check_wait "C8 high temp -> temp stop with cmd=0" '[ "$(hlos)" = "1" ] && [ "$(cmdv)" = "0" ] && [ "$(st)" = "stopped:temp" ]' "hlos=$(hlos) cmd=$(cmdv) state=$(st)"

tmp 370
wait_t 1.6
echo "$NOW" >"$MOD/last_calib_ts"
cap 55
wait_t 1.4

# C9：校准期间拔线复位
rm -f "$MOD/calib.snooze"
echo "$(( $(date +%s) - 40 * 86400 ))" >"$MOD/last_calib_ts"
check_wait "C9 calibration restarts" 'echo "$(rd "$MOD/calib.state")" | grep -q "^1:"' "calib=$(rd "$MOD/calib.state")"
cable 0
check_wait "C9 unplug aborts calibration" '[ -z "$(rd "$MOD/calib.state")" ]' "calib=$(rd "$MOD/calib.state")"
check_wait "C9 unplug zeroes nodes" '[ "$(hlos)" = "0" ] && [ "$(cmdv)" = "0" ]' "hlos=$(hlos) cmd=$(cmdv)"
cable 1
wait_t 1.0

# C10：18 小时超时熔断（用新进程构造，避免与上一轮启动校准竞态）
kill -TERM "$CPID" 2>/dev/null
wait_t 1.0
kill -0 "$CPID" 2>/dev/null && kill -KILL "$CPID" 2>/dev/null
echo "$NOW" >"$MOD/last_calib_ts"
cap 55
tmp 350
cable 1
MODDIR="$MOD" /bin/sh "$MOD/qsc_mock.sh" &
CPID=$!
wait_t 1.5
# 进程启动时会清空上次遗留的校准状态（重启复位），所以启动后再注入超时现场
echo "1:$(( $(date +%s) - 19 * 3600 ))" >"$MOD/calib.state"
check_wait "C10 stale calibration times out" '[ -z "$(rd "$MOD/calib.state")" ]' "calib=$(rd "$MOD/calib.state")"
check_wait "C10 timeout returns to bypass with cmd=0" '[ "$(hlos)" = "1" ] && [ "$(cmdv)" = "0" ]' "hlos=$(hlos) cmd=$(cmdv) state=$(st)"
check_wait "C10 timeout reschedules next calibration" 'grep -q 强制中止 "$MOD/log.log"' "$(grep 强制中止 "$MOD/log.log" | tail -1)"

# C10b：高温暂停校准，进度保留在 calib.pause，温度恢复后原阶段继续
rm -f "$MOD/calib.snooze" "$MOD/calib.pause" "$MOD/calib.state" "$MOD/calib.topoff"
echo "$(( $(date +%s) - 40 * 86400 ))" >"$MOD/last_calib_ts"
cap 55
tmp 350
check_wait "C10b calibration starts" 'wait_until "echo \"\$(rd \"\$MOD/calib.state\")\" | grep -q \"^1:\""' "calib=$(rd "$MOD/calib.state")"
cap 80
tmp 460
check_wait "C10b high temp pauses calibration" 'wait_until "[ -f \"\$MOD/calib.pause\" ] || [ -n \"\$(rd \"\$MOD/calib.snooze\")\" ]"' "pause=$(rd "$MOD/calib.pause") calib=$(rd "$MOD/calib.state")"
check_wait "C10b pause keeps stage 1 progress" 'wait_until "echo \"\$(rd \"\$MOD/calib.pause\")\" | grep -q \"^1:\""' "pause=$(rd "$MOD/calib.pause") snooze=$(rd "$MOD/calib.snooze")"
check "C10b paused calibration does not restart phase 1" '[ ! -f "$MOD/calib.state" ]' "calib=$(rd "$MOD/calib.state")"
tmp 370
check_wait "C10b temperature recovered resumes stage 1" 'wait_until "[ -f \"\$MOD/calib.state\" ]"' "calib=$(rd "$MOD/calib.state") pause=$(rd "$MOD/calib.pause")"
check_wait "C10b resumed stage 1 keeps discharging to 30%" 'wait_until "[ \"\$(cmdv)\" = \"1\" ] && [ \"\$(hlos)\" = \"1\" ]"' "hlos=$(hlos) cmd=$(cmdv) desc=$(desc)"
cap 30
check_wait "C10b resumed calibration reaches phase 2" 'wait_until "echo \"\$(rd \"\$MOD/calib.state\")\" | grep -q \"^2:\""' "calib=$(rd "$MOD/calib.state") desc=$(desc)"
# 收尾：直接结束这次校准，回到常规旁路
cap 55
rm -f "$MOD/calib.state" "$MOD/calib.pause" "$MOD/calib.snooze" "$MOD/calib.topoff"
echo "$NOW" >"$MOD/last_calib_ts"
wait_t 1.6

# C11：calibration_switch=0 不触发
rm -f "$MOD/calib.snooze"
echo "$(( $(date +%s) - 40 * 86400 ))" >"$MOD/last_calib_ts"
sed -i 's/^calibration_switch=.*/calibration_switch=0/' "$MOD/config.conf"
wait_t 1.6
check "C11 switch=0 never starts calibration" '[ -z "$(rd "$MOD/calib.state")" ] && [ "$(hlos)" = "1" ]' "calib=$(rd "$MOD/calib.state") hlos=$(hlos)"
sed -i 's/^calibration_switch=.*/calibration_switch=1/' "$MOD/config.conf"
echo "$NOW" >"$MOD/last_calib_ts"

# C12：高温暂停期间拔线，必须丢弃暂停进度
rm -f "$MOD/calib.snooze" "$MOD/calib.state" "$MOD/calib.topoff" "$MOD/calib.pause"
echo "$(( $(date +%s) - 40 * 86400 ))" >"$MOD/last_calib_ts"
cap 55
tmp 350
check_wait "C12 calibration starts" 'wait_until "echo \"$(rd "$MOD/calib.state")\" | grep -q \"^1:\""' "calib=$(rd "$MOD/calib.state")"
tmp 460
check_wait "C12 high temp pauses" 'wait_until "[ -f \"$MOD/calib.pause\" ]"' "pause=$(rd "$MOD/calib.pause")"
cable 0
check_wait "C12 unplug discards paused calibration" 'wait_until "[ ! -f \"$MOD/calib.pause\" ]"' "pause=$(rd "$MOD/calib.pause")"
cable 1
tmp 370
wait_t 2.0
check "C12 paused calibration must not resume after replug" '[ ! -f "$MOD/calib.state" ] && [ ! -f "$MOD/calib.pause" ]' "calib=$(rd "$MOD/calib.state") pause=$(rd "$MOD/calib.pause")"
rm -f "$MOD/calib.snooze"
echo "$NOW" >"$MOD/last_calib_ts"
cap 55
wait_t 1.4

# C13：高温暂停期间关闭校准开关，必须丢弃暂停进度
rm -f "$MOD/calib.snooze" "$MOD/calib.state" "$MOD/calib.pause"
echo "$(( $(date +%s) - 40 * 86400 ))" >"$MOD/last_calib_ts"
cap 55
tmp 350
check_wait "C13 calibration starts" 'wait_until "echo \"$(rd "$MOD/calib.state")\" | grep -q \"^1:\""' "calib=$(rd "$MOD/calib.state")"
tmp 460
check_wait "C13 high temp pauses" 'wait_until "[ -f \"$MOD/calib.pause\" ]"' "pause=$(rd "$MOD/calib.pause")"
sed -i 's/^calibration_switch=.*/calibration_switch=0/' "$MOD/config.conf"
check_wait "C13 switch=0 discards paused calibration" 'wait_until "[ ! -f \"$MOD/calib.pause\" ]"' "pause=$(rd "$MOD/calib.pause")"
tmp 370
wait_t 2.0
check "C13 paused calibration must not resume with switch=0" '[ ! -f "$MOD/calib.state" ]' "calib=$(rd "$MOD/calib.state")"
sed -i 's/^calibration_switch=.*/calibration_switch=1/' "$MOD/config.conf"
rm -f "$MOD/calib.snooze"
echo "$NOW" >"$MOD/last_calib_ts"
cap 55
wait_t 1.4

# C14：高温暂停期间关闭模块，必须丢弃暂停进度
rm -f "$MOD/calib.snooze" "$MOD/calib.state" "$MOD/calib.pause"
echo "$(( $(date +%s) - 40 * 86400 ))" >"$MOD/last_calib_ts"
cap 55
tmp 350
check_wait "C14 calibration starts" 'wait_until "echo \"$(rd "$MOD/calib.state")\" | grep -q \"^1:\""' "calib=$(rd "$MOD/calib.state")"
tmp 460
check_wait "C14 high temp pauses" 'wait_until "[ -f \"$MOD/calib.pause\" ]"' "pause=$(rd "$MOD/calib.pause")"
touch "$MOD/off"
check_wait "C14 off discards paused calibration" 'wait_until "[ ! -f \"$MOD/calib.pause\" ]"' "pause=$(rd "$MOD/calib.pause")"
# 把周期改成「刚校准完」，这样重新启用后不会因为到期而合法地开启一次新校准
echo "$NOW" >"$MOD/last_calib_ts"
rm -f "$MOD/calib.snooze"
rm -f "$MOD/off"
tmp 370
wait_t 2.0
check "C14 paused calibration must not resume after off" '[ ! -f "$MOD/calib.state" ] && [ ! -f "$MOD/calib.pause" ]' "calib=$(rd "$MOD/calib.state") pause=$(rd "$MOD/calib.pause") desc=$(desc)"
rm -f "$MOD/calib.snooze"
echo "$NOW" >"$MOD/last_calib_ts"
cap 55
wait_t 1.4

# C15：阶段 2 电量瞬时读空不得清掉饱和计时
rm -f "$MOD/calib.snooze" "$MOD/calib.state" "$MOD/calib.pause" "$MOD/calib.topoff"
echo "$(( $(date +%s) - 40 * 86400 ))" >"$MOD/last_calib_ts"
cap 55
tmp 350
check_wait "C15 calibration starts" 'wait_until "echo \"$(rd "$MOD/calib.state")\" | grep -q \"^1:\""' "calib=$(rd "$MOD/calib.state")"
cap 30
check_wait "C15 phase 2 begins" 'wait_until "echo \"$(rd "$MOD/calib.state")\" | grep -q \"^2:\""' "calib=$(rd "$MOD/calib.state")"
cap 100
check_wait "C15 topoff timer set" 'wait_until "[ -n \"$(rd "$MOD/calib.topoff")\" ]"' "topoff=$(rd "$MOD/calib.topoff")"
rm -f "$SYS/power_supply/battery/capacity"
wait_t 2.0
check "C15 cap read failure keeps topoff timer" '[ -n "$(rd "$MOD/calib.topoff")" ]' "topoff=$(rd "$MOD/calib.topoff") state=$(st)"
cap 100
check_wait "C15 cap recovered, still phase 2" 'wait_until "echo \"$(rd "$MOD/calib.state")\" | grep -q \"^2:\""' "calib=$(rd "$MOD/calib.state")"
rm -f "$MOD/calib.state" "$MOD/calib.topoff" "$MOD/calib.snooze"
echo "$NOW" >"$MOD/last_calib_ts"
cap 55
wait_t 1.6

# ---------------------------------------------------------------------------
echo "== log rotation =="
# 默认上限 500，超过后裁剪为最后 200 行
sed -i 's/^log_max_lines=.*/log_max_lines=500/' "$MOD/config.conf"
: >"$MOD/log.log"
i=0
while [ $i -lt 600 ]; do
  echo "2026-12-02 00:00:00 filler line $i" >>"$MOD/log.log"
  i=$((i + 1))
done
# 拔插一次制造真实日志写入，触发裁剪
cable 0
wait_t 1.2
cable 1
wait_t 1.4
check_wait "R1 log trimmed to 200 lines" '[ "$(wc -l <"$MOD/log.log")" -le 210 ] && [ "$(wc -l <"$MOD/log.log")" -ge 190 ]' "lines=$(wc -l <"$MOD/log.log")"
check "R2 no log.log.tmp left behind" '[ ! -f "$MOD/log.log.tmp" ]' "tmp exists"
check "R3 newest line kept" 'tail -n 5 "$MOD/log.log" | grep -q "电量"' "$(tail -n 3 "$MOD/log.log")"

sed -i 's/^log_max_lines=.*/log_max_lines=0/' "$MOD/config.conf"
: >"$MOD/log.log"
i=0
while [ $i -lt 600 ]; do
  echo "filler $i" >>"$MOD/log.log"
  i=$((i + 1))
done
cable 0
wait_t 1.2
cable 1
wait_t 1.4
check "R4 log_max_lines=0 disables trimming" '[ "$(wc -l <"$MOD/log.log")" -ge 600 ]' "lines=$(wc -l <"$MOD/log.log")"
sed -i 's/^log_max_lines=.*/log_max_lines=500/' "$MOD/config.conf"

kill -TERM "$CPID" 2>/dev/null
wait_t 0.8
kill -0 "$CPID" 2>/dev/null && kill -KILL "$CPID" 2>/dev/null
check "Z1 final cleanup zeroes nodes" '[ "$(hlos)" = "0" ] && [ "$(cmdv)" = "0" ]' "hlos=$(hlos) cmd=$(cmdv)"
check "Z2 cleanup removes calibration state files" '[ ! -f "$MOD/calib.state" ] && [ ! -f "$MOD/calib.topoff" ]' "calib=$(rd "$MOD/calib.state")"

kill "$EMU" 2>/dev/null
wait "$EMU" 2>/dev/null

echo "== RESULT: PASS=$PASS FAIL=$FAIL =="
echo "== LOG TAIL =="
tail -n 30 "$MOD/log.log" 2>/dev/null
[ "$FAIL" = "0" ] || exit 1
rm -rf "$T"
