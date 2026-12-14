#!/system/bin/sh
# 旁路开关节点候选池扫描（v71）：逐个写"停充值"→观察电池电流→确认停充生效→恢复→固化 switch.conf
# 被 Bypass_Charge.sh（旁路停充失效时自动降级）与 detect.sh（手动检测验证）共用。
# 调用约定：SCAN_MODDIR=模块目录；scan_switch <失效节点> <充电态基线|ibat|>；成功返回 0，
# 结果在 SCAN_FOUND_NODE / SCAN_FOUND_OFF / SCAN_FOUND_ON，并固化 $SCAN_MODDIR/switch.conf。
SCAN_MODDIR=${SCAN_MODDIR:-/data/adb/modules/panglu}
SCAN_B=/sys/class/power_supply/battery
SCAN_U=/sys/class/power_supply/usb

scan_log(){ echo "$(date '+%m-%d %H:%M:%S') scan: $*" >> $SCAN_MODDIR/service.log 2>/dev/null; }
scan_abs(){ a=$1; case "$a" in ''|*[!0-9-]*) a=0 ;; esac; [ "$a" -lt 0 ] && a=$((0-a)); echo "$a"; }
# 连续采样 3 秒取 |ibat| 峰值（mA），抵抗瞬态抖动
scan_peak(){ m=0; mv=0; i=0; while [ $i -lt 3 ]; do v=$(cat $SCAN_B/current_now 2>/dev/null); av=$(scan_abs "$v"); case "$av" in ''|*[!0-9]*) av=0 ;; esac; [ "$av" -gt "$m" ] && { m=$av; mv=$v; }; i=$((i+1)); sleep 1; done; echo "$mv"; }
# 停充是否生效：输入在线 且 峰值|ibat|≤120mA，或降为基线一半以下（限流型节点）
scan_effective(){
	onl=$(cat $SCAN_U/online 2>/dev/null)
	[ "$onl" = "1" ] || return 1
	ib=$(scan_abs "$(cat $SCAN_B/current_now 2>/dev/null)")
	case "$ib" in ''|*[!0-9]*) ib=0 ;; esac
	[ "$ib" -le 120 ] && return 0
	case "$1" in ''|0) return 1 ;; esac
	[ "$ib" -le $(( $1 / 2 )) ] && return 0
	return 1
}
# 内置候选池（可写节点，按家族常见度排序；device.conf 的 SWITCH_POOL 可覆盖）
scan_pool(){
	if [ -n "$SWITCH_POOL" ]; then echo "$SWITCH_POOL"; return; fi
	for f in \
		/sys/class/oplus_chg/battery/mmi_charging_enable \
		/sys/devices/virtual/oplus_chg/battery/mmi_charging_enable \
		/sys/class/power_supply/battery/charging_enabled \
		/sys/class/power_supply/battery/battery_charging_enabled \
		/sys/class/power_supply/battery/charge_disable \
		/sys/class/qcom-battery/restrict_chg \
		/sys/class/power_supply/battery/charge_control_limit
	do [ -w "$f" ] && echo "$f"; done
}
# 单节点验证：按节点类型构造停充值序列，逐值写→观察→恢复
scan_try_node(){
	f=$1; base_peak=$2
	orig=$(cat "$f" 2>/dev/null | tr -d '\n\t ')
	case "$orig" in ''|*[!0-9]*) return 1 ;; esac
	case "$f" in
		*charge_control_limit*)
			mx=$(cat "${f%/*}/charge_control_limit_max" 2>/dev/null)
			case "$mx" in ''|*[!0-9]*) mx=0 ;; esac
			stops="0 $mx" ;;
		*restrict_chg*) stops="1 0" ;;
		*) stops="0 1" ;;
	esac
	for sv in $stops; do
		[ "$sv" = "$orig" ] && continue
		echo "$sv" > "$f" 2>/dev/null || continue
		sleep 3
		if scan_effective "$base_peak"; then
			echo "$orig" > "$f" 2>/dev/null
			sleep 1
			scan_log "hit node=$f off=$sv on=$orig"
			SCAN_FOUND_NODE=$f; SCAN_FOUND_OFF=$sv; SCAN_FOUND_ON=$orig
			return 0
		fi
		scan_log "no_effect node=$f off=$sv orig=$orig"
		echo "$orig" > "$f" 2>/dev/null
		sleep 1
	done
	return 1
}
# 主入口：遍历候选池（跳过失效节点），命中即固化
scan_switch(){
	bad=$1; bp=$2
	case "$bp" in ''|*[!0-9]*) bp=0 ;; esac
	SCAN_FOUND_NODE=""; SCAN_FOUND_OFF=""; SCAN_FOUND_ON=""
	for f in $(scan_pool); do
		[ "$f" = "$bad" ] && continue
		scan_log "try $f"
		if scan_try_node "$f" "$bp"; then
			{
				echo "node=$SCAN_FOUND_NODE"
				echo "off=$SCAN_FOUND_OFF"
				echo "on=$SCAN_FOUND_ON"
			} > $SCAN_MODDIR/switch.conf
			scan_log "saved switch.conf"
			return 0
		fi
	done
	scan_log "no effective switch node"
	return 1
}
