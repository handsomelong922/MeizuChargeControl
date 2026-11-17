#!/system/bin/sh
# Recover router power-only USB enumeration without touching charge-control nodes.
MODDIR=${MODDIR:-${0%/*}}
LOG="$MODDIR/usb-retry.log"
CONF="$MODDIR/config.conf"
VOLTAGE=/sys/class/power_supply/usb/voltage_now
ONLINE=/sys/class/power_supply/usb/online
POLL=2

cfg() {
	_v=$(grep -E "^[[:space:]]*$1[[:space:]]*=" "$CONF" 2>/dev/null | tail -n 1 | sed 's/^[^=]*=//' | tr -d ' \t\r')
	echo "$_v"
}

is_num() {
	case "$1" in ''|*[!0-9]*) return 1 ;; esac
	return 0
}

load_config() {
	retry_switch=$(cfg usb_retry_switch)
	case "$retry_switch" in 0|1) ;; *) retry_switch=1 ;; esac
	retry_wait=$(cfg usb_retry_wait)
	is_num "$retry_wait" || retry_wait=30
	[ "$retry_wait" -lt 1 ] && retry_wait=1
	[ "$retry_wait" -gt 3600 ] && retry_wait=3600
	max_tries=$(cfg usb_retry_max)
	is_num "$max_tries" || max_tries=2
	[ "$max_tries" -gt 2 ] && max_tries=2
}

log() {
	echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >>"$LOG" 2>/dev/null
}

usb_tethering_state() {
	# sys.usb.state reports gadget configuration, not a live tether session.
	_tether_dump=$(dumpsys tethering 2>/dev/null)
	_tether_line=$(echo "$_tether_dump" | grep -E '^[[:space:]]*rndis[0-9]*[[:space:]]+-[[:space:]]+TetheredState[[:space:]]+-[[:space:]]+lastError = 0' | head -n 1)
	if [ -n "$_tether_line" ]; then
		echo "active:$_tether_line"
		return 0
	fi
	_tether_line=$(echo "$_tether_dump" | grep -E '^[[:space:]]*rndis[0-9]*[[:space:]]+-' | head -n 1)
	if [ -n "$_tether_line" ]; then
		echo "inactive:$_tether_line"
	else
		echo "inactive:no-rndis-interface"
	fi
	return 1
}

externally_powered() {
	_online=$(cat "$ONLINE" 2>/dev/null | tr -d '\r\n ')
	_voltage=$(cat "$VOLTAGE" 2>/dev/null | tr -d '\r\n ')
	[ "$_online" = 1 ] && return 0
	case "$_voltage" in ''|*[!0-9]*) return 1 ;; esac
	[ "$_voltage" -ge 4000000 ] 2>/dev/null
}

tries=0
elapsed=0
last_state=""
log "USB power-only watcher started"

while true; do
	load_config
	if [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/off" ]; then
		tries=0
		elapsed=0
		sleep "$POLL"
		continue
	fi
	if [ "$retry_switch" != 1 ]; then
		tries=0
		elapsed=0
		last_state=disabled
		sleep "$POLL"
		continue
	fi

	state=$(getprop sys.usb.state | tr -d '\r\n ')
	if ! externally_powered; then
		[ "$last_state" != unplugged ] && log "external USB power absent; retry counter reset"
		tries=0
		elapsed=0
		last_state=unplugged
	else
		tether_status=$(usb_tethering_state)
		case "$tether_status" in
		active:*)
			if [ "$last_state" != tethering ]; then
				log "USB tethering service active ($tether_status; gadget=$state); retry stopped"
			fi
			tries=0
			elapsed=0
			last_state=tethering
			;;
		*)
			if [ "$last_state" != no-tethering ]; then
				log "USB powered but tethering service inactive ($tether_status; gadget=$state); waiting ${retry_wait}s"
				last_state=no-tethering
			fi
			if [ "$tries" -lt "$max_tries" ]; then
				if [ "$elapsed" -ge "$retry_wait" ]; then
					tries=$((tries + 1))
					log "USB gadget reset attempt $tries/$max_tries (gadget=$state; $tether_status)"
					if svc usb resetUsbGadget >/dev/null 2>&1; then
						log "USB gadget reset command accepted (attempt $tries)"
					else
						log "USB gadget reset command failed (attempt $tries)"
					fi
					elapsed=0
				else
					elapsed=$((elapsed + POLL))
				fi
			fi
			;;
		esac
	fi
	sleep "$POLL"
done
