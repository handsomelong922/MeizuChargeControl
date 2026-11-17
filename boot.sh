#!/system/bin/sh
# 备用启动入口：拷到 /data/adb/service.d/ 后由 root 管理器在开机时执行。
# 主要用途是当管理器的模块 service.sh 没有被触发时兜底。
DST=/data/adb/modules/meizu_charge_control

[ -f "$DST/disable" ] && exit 0
[ -x "$DST/service.sh" ] || exit 0

# 已经有守护在跑就不重复启动
# 注意：grep 的进程自身命令行也含这个字符串，必须用 [x] 技巧避免自匹配
if ps -A -o ARGS 2>/dev/null | grep -q "[m]eizu_charge_control/service.sh"; then
	exit 0
fi

nohup sh "$DST/service.sh" >/dev/null 2>&1 &
exit 0
