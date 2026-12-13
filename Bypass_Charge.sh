#!/system/bin/sh
MODDIR=${0%/*}
# 充电开关节点：OPPO/一加私有节点优先，高通 pmic_glink 机型回退 charging_enabled
# 两者语义一致：1=正常充电，0=停止充电（适配器直供主板，真旁路）
if [ -f /sys/class/oplus_chg/battery/mmi_charging_enable ]; then
	MMI_CHG_FILE=/sys/class/oplus_chg/battery/mmi_charging_enable
elif [ -f /sys/class/power_supply/battery/charging_enabled ]; then
	MMI_CHG_FILE=/sys/class/power_supply/battery/charging_enabled
else
	MMI_CHG_FILE=""
fi
# 高通 smb5 的 PD 电压上限（可写）：写成 9V 才会请求 9V/PPS 档，一加私有驱动没有这个节点
VOLT_MAX_LIMIT=/sys/class/power_supply/usb/voltage_max_limit
# 驱动报告的本口电压上限（PD 协商上限），用于判断能否升到 9V 档
VOLT_MAX=/sys/class/power_supply/usb/voltage_max
# 插电检测节点，任意一个为 1 即视为已插电
PLUG_ONLINE_FILES="/sys/class/power_supply/usb/online /sys/class/power_supply/wireless/online /sys/class/power_supply/ac/online"
is_plugged()
{
	if [ "$BYPASS_CHARGE_OPTION" == "3" ]; then
		for PLUG_FILE in $PLUG_ONLINE_FILES; do
			if [ -f "$PLUG_FILE" ] && [ "$(cat $PLUG_FILE 2>/dev/null)" == "1" ]; then
				return 0
			fi
		done
		return 1
	fi
	if [[ "$(dumpsys battery)" == *"status: 2"* ]] || [[ "$(dumpsys battery)" == *"status: 5"* ]]; then
		return 0
	fi
	return 1
}
# 旁路电量区间控制：用电池当缓冲池
# 9V 优先策略：只有充电状态才能维持高电压（9V），停充 2 秒内即回落 5V
# 因此电量低于上限时保持充电（9V），达到上限才切旁路，掉到下限重新充电
BAT_CAP_FILE=/sys/class/power_supply/battery/capacity
BAT_CUR_FILE=/sys/class/power_supply/battery/current_now
VOLT_NOW=/sys/class/power_supply/usb/voltage_now
BYPASS_STATE=""
KICK_LAST=0
DRAIN_TICKS=0
RECOVER_LAST=0
CHG_LOW_TICKS=0
CHG_KICK_LAST=0
TICK_N=0
# 9V 踢眠：充电后重新握手/触发 PD 升档，在电压升到 8V+ 的瞬间切断充电，
# 适配器合同停在高压档，实现 9V 旁路。参数 1 表示即使已在 6.5V 以上也强制重握手
# 高通 PD 机型：先把 voltage_max_limit 压到 9V，否则默认会一直停在 5V 档
# 本口能否协商到 8V 以上（9V/PPS 高档）
# 7V PPS / 5V 固定档机型（如 K20 Pro）既等不到升档，断充重握手也只会白充
can_9v()
{
	# OPPO/一加私有充电节点机型：支持 9V/PPS 升档；
	# 该驱动的 voltage_max 不会随协商更新（常报 5V），不能据此判断
	case "$MMI_CHG_FILE" in
		*/oplus_chg/*) return 0 ;;
	esac
	VM=`cat $VOLT_MAX 2>/dev/null`
	case "$VM" in ''|*[!0-9]*) VM=0 ;; esac
	# 读不到上限时按可升压处理，保持旧机型行为
	[ "$VM" -eq 0 ] && return 0
	[ "$VM" -ge 8000000 ] && return 0
	return 1
}
force_9v()
{
	[ -n "$VOLT_MAX_LIMIT" ] && [ -w "$VOLT_MAX_LIMIT" ] || return
	[ "$(cat $VOLT_MAX_LIMIT 2>/dev/null)" == "9000000" ] || echo 9000000 > $VOLT_MAX_LIMIT 2>/dev/null
}
kick_9v()
{
	NOW=`date +%s`
	case "$NOW" in ''|*[!0-9]*) NOW=0 ;; esac
	[ $((NOW - KICK_LAST)) -lt 300 ] && return
	KICK_LAST=$NOW
	force_9v
	# 本口升不到 8V，或机型存在可写 voltage_max_limit（合同由驱动锁定）：
	# 断充重握手只会白充一段电，直接返回（v61 行为，v62 误删导致 5V/7V 档被反复扰动）
	can_9v || return
	[ -w "$VOLT_MAX_LIMIT" ] && return
	# 断充重握手：充 1 最多 12 秒等电压升到 8V 以上再切回旁路
	# 5V 固定合同单次无法恢复时，5 分钟内不再重试，避免反复白充
	echo "1" > $MMI_CHG_FILE
	w=0
	while [ $w -lt 12 ]; do
		sleep 1
		read KICKV < $VOLT_NOW 2>/dev/null
		case "$KICKV" in ''|*[!0-9]*) KICKV=0 ;; esac
		[ "$KICKV" -ge 8000000 ] && break
		w=$((w+1))
	done
	echo "0" > $MMI_CHG_FILE
	[ "$w" -ge 12 ] && echo "kick: still $KICKV V, wait 300s" >> $MODDIR/service.log
}
bypass_tick()
{
	force_9v
	read CAP < $BAT_CAP_FILE 2>/dev/null
	case "$CAP" in ''|*[!0-9]*) return ;; esac
	read VOLT < $VOLT_NOW 2>/dev/null
	case "$VOLT" in ''|*[!0-9]*) VOLT=0 ;; esac
	# 若设置为"仅亮屏旁路"，灭屏时直接恢复充电
	if [ "$(getprop suto.screen_on_bypass_charge)" == "Y" ]; then
		if [[ "$(dumpsys deviceidle | grep mScreenOn)" != *"mScreenOn=true"* ]]; then
			charge_start
			return
		fi
	fi
	# 属性与温度每 5 个 tick（约 10 秒）刷新一次，减少 getprop 子进程
	TICK_N=$((TICK_N+1))
	if [ $((TICK_N % 5)) -eq 1 ]; then
		LOW=`getprop suto.bypass_charge_battery_low`
		HIGH=`getprop suto.bypass_charge_battery_high`
		read TEMP < /sys/class/power_supply/battery/temp 2>/dev/null
	fi
	case "$LOW" in ''|*[!0-9]*) LOW=65 ;; esac
	# 防呆：恢复充电下限不允许低于 65%，避免低电量意外关机
	[ "$LOW" -lt 65 ] && LOW=65
	case "$HIGH" in ''|*[!0-9]*) HIGH=75 ;; esac
	[ "$HIGH" -gt 100 ] && HIGH=100
	[ "$HIGH" -gt "$LOW" ] || HIGH=$(($LOW+5))

	# 状态机（迟滞控制）：≤下限进入充电，充到 ≥上限切旁路，中间区间保持原状态
	# 首次进入且电量低于上限时优先充电（充电态天然协商 9V）
	if [ "$CAP" -le "$LOW" ]; then
		BYPASS_STATE="charge"
	elif [ "$CAP" -ge "$HIGH" ]; then
		BYPASS_STATE="bypass"
	fi
	[ -z "$BYPASS_STATE" ] && BYPASS_STATE="charge"

	if [ "$BYPASS_STATE" == "charge" ]; then
		# 9V 看门狗：充电态电压持续 30 秒低于 7.5V（SVOOC 未握手/掉档）→ 断电 3 秒重握手拉回 9V
		# 电池 ≥39.5℃ 时放弃重握手（温度门禁下反复重握手会卡死 voocphy），并带 300 秒冷却
		CHGV="$VOLT"
		case "$TEMP" in ''|*[!0-9]*) TEMP=0 ;; esac
		if can_9v && [ "$CHGV" -ge 6000000 ] && [ "$CHGV" -lt 7500000 ] && [ "$TEMP" -lt 395 ]; then
			CHG_LOW_TICKS=$((CHG_LOW_TICKS+1))
		else
			CHG_LOW_TICKS=0
		fi
		if [ "$CHG_LOW_TICKS" -ge 5 ]; then
			CHG_LOW_TICKS=0
			NOW=`date +%s`
			case "$NOW" in ''|*[!0-9]*) NOW=0 ;; esac
			if [ $((NOW - CHG_KICK_LAST)) -ge 300 ]; then
				CHG_KICK_LAST=$NOW
				echo "0" > $MMI_CHG_FILE
				sleep 3
				echo "1" > $MMI_CHG_FILE
			fi
		fi
		charge_start
		DRAIN_TICKS=0
		return
	fi

	# 旁路态：先停充，再保证电压停在高压档
	charge_stop
	CHG_LOW_TICKS=0

	# 9V 保持：电压掉回低压档，或电池持续放电（卡 suspend），都踢一次 9V
	read CUR < $BAT_CUR_FILE 2>/dev/null
	case "$CUR" in ''|*[!0-9]*) CUR=0 ;; esac
	NEEDKICK=0
	DRAINKICK=0
	[ "$VOLT" -lt 7500000 ] && NEEDKICK=1
	if [ "$CUR" -gt 300 ]; then
		DRAIN_TICKS=$((DRAIN_TICKS+1))
		[ "$DRAIN_TICKS" -ge 20 ] && DRAINKICK=1
	else
		DRAIN_TICKS=0
	fi
	if [ "$DRAINKICK" == "1" ]; then
		kick_9v
		DRAIN_TICKS=0
	elif [ "$NEEDKICK" == "1" ]; then
		kick_9v
		DRAIN_TICKS=0
	fi
}
set_sys_def_scaling_governor()
{
	local i=60
	while [ $i -gt 0 ]; do
		if [ "$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_governor)" ==  "performance" ]; then
			sleep 1
			i=$(($i-1))
		else
			SYS_DEF_SCALING_GOVERNOR=`cat /sys/devices/system/cpu/cpufreq/policy0/scaling_governor`
			i=0
		fi
	done
	if [ -z "$SYS_DEF_SCALING_GOVERNOR" ]; then
		if [[ "$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_available_governors)" == *"walt"* ]]; then
			SYS_DEF_SCALING_GOVERNOR=walt
		elif [[ "$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_available_governors)" == *"schedutil"* ]]; then
			SYS_DEF_SCALING_GOVERNOR=schedutil
		elif [[ "$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_available_governors)" == *"ondemand"* ]]; then
			SYS_DEF_SCALING_GOVERNOR=ondemand
		else
			exit 1
		fi
	fi
}
revise_sys_input_charge_control_limit_max()
{
	for SYS_CHARGE_CONTROL_LIMIT in $SYS_CHARGE_CONTROL_LIMIT_FILE; do
		SYS_INPUT_CHARGE_CONTROL_LIMIT_MAX=0
		while true; do
			if [ "$SYS_INPUT_CHARGE_CONTROL_LIMIT_MAX" -gt "100" ]; then
				exit 1
			elif echo $SYS_INPUT_CHARGE_CONTROL_LIMIT_MAX > $SYS_CHARGE_CONTROL_LIMIT; then
				SYS_INPUT_CHARGE_CONTROL_LIMIT_MAX=$(($SYS_INPUT_CHARGE_CONTROL_LIMIT_MAX+1))
			else
				SYS_INPUT_CHARGE_CONTROL_LIMIT_MAX=$(($SYS_INPUT_CHARGE_CONTROL_LIMIT_MAX-1))
				BYPASS_CHARGE_OPTION=2
				return
			fi
		done
	done
}
check_bypass_charge_support()
{
	if [ -e "$MMI_CHG_FILE" ]; then
		BYPASS_CHARGE_OPTION=3
		return
	fi
	SYS_CHARGE_CURRENT_FILE=`ls /sys/class/power_supply/battery/*charge_current /sys/class/power_supply/battery/current_max /sys/class/power_supply/battery/thermal_input_current 2>/dev/null`
	SYS_CHARGE_CONTROL_LIMIT_FILE=`ls /sys/class/power_supply/battery/charge_control_limit 2>/dev/null`
	for SYS_CHARGE_CURRENT in $SYS_CHARGE_CURRENT_FILE; do
		if [ "$(cat $SYS_CHARGE_CURRENT)" -gt "$(getprop suto.sys_charge_current)" ]; then
			setprop suto.sys_charge_current "$(cat $SYS_CHARGE_CURRENT)"
		fi
	done
	if [ -z "$(getprop suto.bypass_charge_current)" ]; then
		setprop suto.bypass_charge_current "0"
	fi
	if [ "$(getprop suto.sys_charge_current)" -ge "0" ] && [ -n "$SYS_CHARGE_CURRENT_FILE" ]; then
		BYPASS_CHARGE_OPTION=1
		if [ "$(getprop suto.sys_charge_current)" == "0" ]; then
			setprop suto.sys_charge_current "5000000"
		fi
	elif [ -n "$SYS_CHARGE_CONTROL_LIMIT_FILE" ]; then
		revise_sys_input_charge_control_limit_max
	else
		exit 1
	fi
}
performance_mode()
{
	for CPU in `ls /sys/devices/system/cpu/cpu*/online`; do
		[ -f $CPU ] && echo "1" > $CPU
	done
	for SCALING_GOVERNOR_PATH in `ls /sys/devices/system/cpu/cpufreq/policy*/scaling_governor`; do
		[[ "$(cat ${SCALING_GOVERNOR_PATH%/*}/scaling_available_governors)" == *"performance"* ]] && echo "performance" > $SCALING_GOVERNOR_PATH
	done
	if [ -f /sys/devices/system/cpu/qcom_lpm/parameters/sleep_disabled ]; then
		echo "1" > /sys/devices/system/cpu/qcom_lpm/parameters/sleep_disabled
	elif [ -f /sys/module/lpm_levels/parameters/sleep_disabled ]; then
		echo "Y" > /sys/module/lpm_levels/parameters/sleep_disabled
	fi
	for POLICY_PATH in `ls -d /sys/devices/system/cpu/cpufreq/policy*`; do
		if [ -f ${POLICY_PATH}/cpuinfo_max_freq ] && [ -f ${POLICY_PATH}/scaling_min_freq ]; then
			echo "$(cat ${POLICY_PATH}/cpuinfo_max_freq)" > ${POLICY_PATH}/scaling_min_freq
		fi
	done
}
balanced_mode()
{
	for CPU in `ls /sys/devices/system/cpu/cpu*/online`; do
		[ -f $CPU ] && echo "1" > $CPU
	done
	for SCALING_GOVERNOR_PATH in `ls /sys/devices/system/cpu/cpufreq/policy*/scaling_governor`; do
		[[ "$(cat ${SCALING_GOVERNOR_PATH%/*}/scaling_available_governors)" == *"$SYS_DEF_SCALING_GOVERNOR"* ]] && echo "$SYS_DEF_SCALING_GOVERNOR" > $SCALING_GOVERNOR_PATH
	done
	if [ -f /sys/devices/system/cpu/qcom_lpm/parameters/sleep_disabled ]; then
		echo "0" > /sys/devices/system/cpu/qcom_lpm/parameters/sleep_disabled
	elif [ -f /sys/module/lpm_levels/parameters/sleep_disabled ]; then
		echo "N" > /sys/module/lpm_levels/parameters/sleep_disabled
	fi
	for POLICY_PATH in `ls -d /sys/devices/system/cpu/cpufreq/policy*`; do
		if [ -f ${POLICY_PATH}/cpuinfo_min_freq ] && [ -f ${POLICY_PATH}/scaling_min_freq ]; then
			echo "$(cat ${POLICY_PATH}/cpuinfo_min_freq)" > ${POLICY_PATH}/scaling_min_freq
		fi
	done
}
charge_stop()
{
	if [ "$BYPASS_CHARGE_OPTION" == "3" ]; then
		if [ "$(cat $MMI_CHG_FILE 2>/dev/null)" != "0" ]; then
			echo "0" > $MMI_CHG_FILE
		fi
		return
	fi
	[ "$(pidof mi_thermald)" -gt "0" ] && pgrep -f mi_thermald|xargs kill -19
	if [ "$BYPASS_CHARGE_OPTION" ==  "1" ]; then
		for SYS_CHARGE_CURRENT in $SYS_CHARGE_CURRENT_FILE; do
			if [ "$(cat $SYS_CHARGE_CURRENT)" != "$(getprop suto.bypass_charge_current)" ]; then
				chmod a+rw $SYS_CHARGE_CURRENT
				echo "$(getprop suto.bypass_charge_current)" > $SYS_CHARGE_CURRENT
				if [ "$(cat $SYS_CHARGE_CURRENT)" -gt "$(getprop suto.bypass_charge_current)" ]; then
					BYPASS_CHARGE_OPTION_WEIGHT_SUM=$(($BYPASS_CHARGE_OPTION_WEIGHT_SUM+1))
					if [ "$BYPASS_CHARGE_OPTION_WEIGHT_SUM" -gt "6" ]; then
						revise_sys_input_charge_control_limit_max
						BYPASS_CHARGE_OPTION_WEIGHT_SUM=1
					fi
				else
					BYPASS_CHARGE_OPTION_WEIGHT_SUM=1
				fi
			fi
		done
	elif [ "$BYPASS_CHARGE_OPTION" ==  "2" ]; then
		for SYS_CHARGE_CONTROL_LIMIT in $SYS_CHARGE_CONTROL_LIMIT_FILE; do
			if [ "$(cat $SYS_CHARGE_CONTROL_LIMIT)" != "$SYS_INPUT_CHARGE_CONTROL_LIMIT_MAX" ]; then
				chmod a+rw $SYS_CHARGE_CONTROL_LIMIT
				echo "$SYS_INPUT_CHARGE_CONTROL_LIMIT_MAX" > $SYS_CHARGE_CONTROL_LIMIT
				if [ "$(cat $SYS_CHARGE_CONTROL_LIMIT)" -lt "$SYS_INPUT_CHARGE_CONTROL_LIMIT_MAX" ]; then
					BYPASS_CHARGE_OPTION_WEIGHT_SUM=$(($BYPASS_CHARGE_OPTION_WEIGHT_SUM+1))
					if [ "$BYPASS_CHARGE_OPTION_WEIGHT_SUM" -gt "6" ]; then
						check_bypass_charge_support
						BYPASS_CHARGE_OPTION_WEIGHT_SUM=1
					fi
				else
					BYPASS_CHARGE_OPTION_WEIGHT_SUM=1
				fi
			fi
		done
	fi
}
charge_start()
{
	if [ "$BYPASS_CHARGE_OPTION" == "3" ]; then
		if [ "$(cat $MMI_CHG_FILE 2>/dev/null)" != "1" ]; then
			echo "1" > $MMI_CHG_FILE
		fi
		return
	fi
	[ "$(pidof mi_thermald)" -gt "0" ] && pgrep -f mi_thermald|xargs kill -18
	if [ "$BYPASS_CHARGE_OPTION" == "1" ]; then
		for SYS_CHARGE_CURRENT in $SYS_CHARGE_CURRENT_FILE; do
			if [ "$(cat $SYS_CHARGE_CURRENT)" == "$(getprop suto.bypass_charge_current)" ]; then
				chmod a+rw $SYS_CHARGE_CURRENT
				echo "$(getprop suto.sys_charge_current)" > $SYS_CHARGE_CURRENT
			fi
		done
	elif [ "$BYPASS_CHARGE_OPTION" == "2" ]; then
		for SYS_CHARGE_CONTROL_LIMIT in $SYS_CHARGE_CONTROL_LIMIT_FILE; do
			if [ "$(cat $SYS_CHARGE_CONTROL_LIMIT)" == "$SYS_INPUT_CHARGE_CONTROL_LIMIT_MAX" ]; then
				chmod a+rw $SYS_CHARGE_CONTROL_LIMIT
				echo "0" > $SYS_CHARGE_CONTROL_LIMIT
			fi
		done
	fi
}
bypass_charge()
{
	while is_plugged; do
		# WebUI 临时关闭旁路：立即恢复充电并退出旁路循环
		if [ "$(getprop suto.bypass_charge)" != "Y" ]; then
			charge_start
			return
		fi
		sleep 2
		bypass_tick
	done
}
set_sys_def_scaling_governor
check_bypass_charge_support
[ -z "$MMI_CHG_FILE" ] && exit 1
while true; do
	[ -f "$MODDIR/disable" ] && { charge_start; exit 0; }
	sleep 1
	if is_plugged; then
		force_9v
		echo "1" > $MMI_CHG_FILE
		# 插上后先给 PD 最多 12 秒把合同升到 9V，再进入旁路逻辑；
		# 否则充上就断，PD 常停在 5V 固定档，之后只能靠重启恢复。
		# 本口上限不足 8V（7V PPS / 5V 固定档）时等不到升档，直接进旁路
		if can_9v; then
			w=0
			while [ $w -lt 12 ]; do
				read GV < $VOLT_NOW 2>/dev/null
				case "$GV" in ''|*[!0-9]*) GV=0 ;; esac
				[ "$GV" -ge 8000000 ] && break
				sleep 1
				w=$((w+1))
			done
		fi
		[ "$(getprop suto.powered_on_performance_enhancements)" ==  "Y" ] && performance_mode
		BYPASS_STATE=""
		i=1
		while [ "$i" -gt "0" ]; do
			sleep 1
			[ "$(getprop suto.bypass_charge)" ==  "Y" ] && bypass_charge
			BYPASS_CHARGE_OPTION_WEIGHT_SUM=1
			if is_plugged; then
				i=1
			else
				i=0
			fi
		done
	else
		[ "$(getprop suto.powered_on_performance_enhancements)" ==  "Y" ] && balanced_mode
		charge_start
		i=1
		while [ "$i" -gt "0" ]; do
			sleep 6
			if is_plugged; then
				i=0
			else
				i=1
			fi
		done
	fi
done
