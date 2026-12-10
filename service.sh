#!/system/bin/sh
MODDIR=${0%/*}
LOG=${MODDIR}/service.log

log() { echo "$(date '+%m-%d %H:%M:%S') $1" >> "$LOG" 2>/dev/null; }

# 日志轮转
if [ -f "$LOG" ] && [ $(wc -c < "$LOG" 2>/dev/null || echo 0) -gt 65536 ]; then
	mv -f "$LOG" "$LOG.old" 2>/dev/null
fi

wait_sys_boot_completed()
{
	while [ "$(getprop sys.boot_completed)" != "1" ]; do
		sleep 1
	done
}

revise_sys_charge_current()
{
	SYS_CHARGE_CURRENT_FILE=`ls /sys/class/power_supply/battery/*charge_current /sys/class/power_supply/battery/current_max /sys/class/power_supply/battery/thermal_input_current 2>/dev/null`
	while true; do
		if [[ "$(dumpsys battery)" == *"status: 2"* ]] || [[ "$(dumpsys battery)" == *"status: 5"* ]]; then
			for SYS_CHARGE_CURRENT in $SYS_CHARGE_CURRENT_FILE; do
				[ -z "$SYS_CHARGE_CURRENT" ] && exit 1
				if [ "$(cat $SYS_CHARGE_CURRENT)" -gt "$(getprop suto.sys_charge_current)" ]; then
					setprop suto.sys_charge_current "$(cat $SYS_CHARGE_CURRENT)"
					sed -i 's/^suto.sys_charge_current=.*/'"suto.sys_charge_current=$(cat $SYS_CHARGE_CURRENT)"'/g' ${MODDIR}/system.prop
				fi
			done
		fi
		sleep 10
	done
}

# ===== v2 可靠启动逻辑 =====
wait_sys_boot_completed
sleep 5

# 应用 WebUI 保存的配置（旁路开关 / 上限 / 下限）
CFG="$MODDIR/settings.conf"
if [ -f "$CFG" ]; then
	while IFS='=' read -r K V; do
		[ -z "$K" ] && continue
		case "$K" in
			bypass_enabled) [ -n "$V" ] && setprop suto.bypass_charge "$V" ;;
			battery_high)   [ -n "$V" ] && setprop suto.bypass_charge_battery_high "$V" ;;
			battery_low)    [ -n "$V" ] && setprop suto.bypass_charge_battery_low "$V" ;;
		esac
	done < "$CFG"
	log "settings applied: bypass=$(getprop suto.bypass_charge) low=$(getprop suto.bypass_charge_battery_low) high=$(getprop suto.bypass_charge_battery_high)"
fi

# 兜底：system.prop 未及时应用时主动设置，避免静默不启动
if [ -z "$(getprop suto.bypass_charge)" ]; then
	setprop suto.bypass_charge Y
	log "FALLBACK: suto.bypass_charge was empty -> set Y"
fi

# 避免重复启动
if [ -n "$(pidof -s sh 2>/dev/null)" ]; then
	RUNNING=0
	for p in /proc/[0-9]*; do
		c=$(tr '\0' ' ' < $p/cmdline 2>/dev/null)
		case "$c" in *Bypass_Charge.sh*) RUNNING=1; break ;; esac
	done
else
	RUNNING=0
fi

if [ "$RUNNING" == "1" ]; then
	log "Bypass_Charge.sh already running, skip start"
elif [ "$(getprop suto.bypass_charge)" == "Y" ]; then
	nohup sh ${MODDIR}/Bypass_Charge.sh >/dev/null 2>&1 &
	log "STARTED Bypass_Charge.sh (bypass_charge=Y)"
else
	log "SKIP start: suto.bypass_charge=$(getprop suto.bypass_charge)"
fi

log "boot: online=$(cat /sys/class/power_supply/usb/online 2>/dev/null) usbV=$(cat /sys/class/power_supply/usb/voltage_now 2>/dev/null) cap=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null)"

revise_sys_charge_current
