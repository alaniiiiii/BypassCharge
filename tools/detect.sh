#!/system/bin/sh
# 旁路检测（三段式，全程只读；仅 probe 段会按需短暂改变充电状态）
#   detect.sh base  -> 记录充电基线快照（约 1 秒）
#   detect.sh after -> 与基线逐节点对比 + 节点清单 + adapt 块（约 15 秒）
#   detect.sh probe -> 验证开关节点：模块接管时用模块开关切换，否则做受控写测试
OUT_DIR=/sdcard/Download
[ -d "$OUT_DIR" ] || OUT_DIR=/data/local/tmp
OUT="$OUT_DIR/panglu_report.txt"
BASEFILE=/data/local/tmp/panglu_base.txt
MODE=${1:-after}

U=/sys/class/power_supply/usb
B=/sys/class/power_supply/battery
SWF=$B/charging_enabled
[ -f /sys/class/oplus_chg/battery/mmi_charging_enable ] && SWF=/sys/class/oplus_chg/battery/mmi_charging_enable
# v71：候选池扫描库——当前节点被固件忽略时自动逐个验证其他节点（issue #3）
[ -f /data/adb/modules/panglu/tools/scan_switch.sh ] && . /data/adb/modules/panglu/tools/scan_switch.sh
# v74 缺陷③：加载 device.conf，使 SWITCH_POOL 等在「旁路检测」中同样生效
[ -f /data/adb/modules/panglu/device.conf ] && . /data/adb/modules/panglu/device.conf
# v74 缺陷①：加载扫描固化的 switch.conf，检测时用已验证的有效节点而非回退默认节点
FIXED_NODE=""; FIXED_OFF=""; FIXED_ON=""
if [ -f /data/adb/modules/panglu/switch.conf ]; then
	. /data/adb/modules/panglu/switch.conf
	# sw_node/sw_off/sw_on 来自 scan_switch.sh 固化格式；仅当节点仍存在且可写才采用
	case "$sw_node" in
		''|*[!/]*) ;;
		*) [ -w "$sw_node" ] && { FIXED_NODE=$sw_node; FIXED_OFF=$sw_off; FIXED_ON=$sw_on; } ;;
	esac
fi

TMP=/data/local/tmp/panglu_n.$$
mkdir -p "$TMP" 2>/dev/null || TMP=/data/local/tmp
: > "$TMP/nodes"
add() { [ -f "$1" ] && echo "$1" >> "$TMP/nodes"; }

add $U/online
add $U/voltage_now
add $U/current_now
add $U/input_current_now
add $U/real_type
add $U/type
add $B/current_now
add $B/voltage_now
add $B/charge_counter
add $B/status
add $B/capacity
add $B/temp
add $B/charging_enabled
add $B/input_suspend
add /sys/class/oplus_chg/battery/mmi_charging_enable
add /sys/class/oplus_chg/usb/fast_chg_type
add /sys/class/oplus_chg/common/protocol_type
for d in /sys/class/power_supply/* /sys/class/qcom-battery; do
	for f in "$d"/*; do
		bn=$(basename "$f" 2>/dev/null)
		case "$bn" in
			*charging_enable*|*charge_enable*|*input_suspend*|*charge_disable*|*stop_charge*|*mmi_charging*|*charge_current*|*input_current_limit*|*restrict_cur*|*constant_charge_current*|fcc*) add "$f" ;;
		esac
	done
done
sort -u "$TMP/nodes" > "$TMP/nodes.u" 2>/dev/null && mv "$TMP/nodes.u" "$TMP/nodes"

# 只取“像开关”的可写候选（不含 input_suspend，避免切断输入）
# 缺陷⑧：以 scan_pool() 为基准并去重，使「检测」与「候选扫描」用同一节点集
switch_candidates()
{
	seen=""
	emit_unique()
	{
		f=$1
		[ -w "$f" ] || return
		for s in $seen; do [ "$f" -ef "$s" ] 2>/dev/null && return; done
		seen="$seen $f"
		echo "$f"
	}
	# 先纳入内置候选池（含固化节点覆盖的 SWITCH_POOL），保证与 scan_switch 一致
	type scan_pool >/dev/null 2>&1 && for f in $(scan_pool); do emit_unique "$f"; done
	# 再补充动态发现的开关节点
	for d in /sys/class/power_supply/*; do
		for f in "$d"/*; do
			bn=$(basename "$f" 2>/dev/null)
			case "$bn" in
				*mmi_charging*|*charging_enable*|*charge_enable*|*stop_charge*|*charge_disable*)
					emit_unique "$f" ;;
			esac
		done
	done
	[ -w /sys/class/oplus_chg/battery/mmi_charging_enable ] && emit_unique /sys/class/oplus_chg/battery/mmi_charging_enable
}

guess_switch()
{
	# v74 缺陷①：优先用扫描固化的有效节点（如 /sys/devices/virtual/oplus_chg/...），
	# 它不在 switch_candidates() 的遍历路径里，此前会被忽略而回退到失效的默认节点
	[ -n "$FIXED_NODE" ] && { echo "$FIXED_NODE"; return; }
	sw=""
	for f in $(switch_candidates); do
		case "$f" in *mmi_charging_enable*) sw=$f; break ;; esac
	done
	if [ -z "$sw" ]; then
		for f in $(switch_candidates); do
			case "$f" in *charging_enabled*|*charging_enable*) sw=$f; break ;; esac
		done
	fi
	echo "$sw"
}
# v74 缺陷②：节点的停充值/恢复值按来源推断，不再硬编码 0/1
# 固化节点用 switch.conf 记录值；restrict_chg 系为 1=停充/0=恢复；其余默认 0=停充/1=恢复
node_off_value()
{
	if [ "$1" = "$FIXED_NODE" ] && [ -n "$FIXED_OFF" ]; then echo "$FIXED_OFF"; return; fi
	case "$1" in *restrict_chg*) echo 1 ;; *) echo 0 ;; esac
}
node_on_value()
{
	if [ "$1" = "$FIXED_NODE" ] && [ -n "$FIXED_ON" ]; then echo "$FIXED_ON"; return; fi
	case "$1" in *restrict_chg*) echo 0 ;; *) echo 1 ;; esac
}

num() { case "$1" in ''|*[!0-9-]*) echo 0 ;; *) echo "$1" ;; esac; }
abs() { a=$1; [ "$a" -lt 0 ] && a=$((0 - a)); echo "$a"; }
# v80：温度快照（电池温度 + 最高热区温度），日志带温度便于排查系统温控对采样的影响
tsnap()
{
	bt=$(num "$(cat $B/temp 2>/dev/null)")
	ct=0
	for z in /sys/class/thermal/thermal_zone*; do
		t=$(cat $z/type 2>/dev/null)
		case "$t" in *usr|cpu*) ;; *) continue ;; esac
		v=$(cat $z/temp 2>/dev/null)
		case "$v" in ''|*[!0-9]*) continue ;; esac
		[ "$v" -lt 15000 ] && continue
		[ "$v" -gt 120000 ] && continue
		[ "$v" -gt "$ct" ] && ct=$v
	done
	echo "batt_temp=$bt cpu_temp=$ct"
}
# 连续采样 3 秒，返回绝对值最大的电池电流（mA），用于抵抗瞬态抖动
sample_peak()
{
	m=0
	mv=0
	i=0
	while [ "$i" -lt 3 ]; do
		v=$(num "$(cat $B/current_now 2>/dev/null)")
		av=$(abs "$v")
		if [ "$av" -gt "$m" ]; then m=$av; mv=$v; fi
		i=$((i + 1))
		sleep 1
	done
	echo "$mv"
}

emit_adapt()
{
	verified=$1
	swpath=$2
	verdict=$3
	offv=$4
	onv=$5
	cpu=$(for z in /sys/class/thermal/thermal_zone*; do t=$(cat $z/type 2>/dev/null); case "$t" in cpu*) echo "$t";; esac; done | head -4 | tr '\n' ',')
	cpu=$(echo "$cpu" | sed 's/,$//')
	vlimit=""
	[ -w /sys/class/power_supply/usb/voltage_max_limit ] && vlimit=/sys/class/power_supply/usb/voltage_max_limit
	protonode=""
	[ -f /sys/class/oplus_chg/usb/fast_chg_type ] && protonode=/sys/class/oplus_chg/usb/fast_chg_type
	if [ -z "$protonode" ] && [ -f $U/real_type ]; then protonode=$U/real_type; fi
	on=$(cat $U/online 2>/dev/null)
	ib=$(num "$(cat $B/current_now 2>/dev/null)")
	tb=0
	if [ "$on" = "1" ] && [ "$ib" -ge -120 ] && [ "$ib" -le 120 ]; then tb=1; fi
	{
		echo "== adapt =="
		echo "adapt_model=$(getprop ro.product.model) adapt_device=$(getprop ro.product.device) adapt_sdk=$(getprop ro.build.version.sdk)"
		echo "adapt_rom=$(getprop ro.build.display.id)"
		echo "adapt_kernel=$(uname -r)"
		echo "adapt_switch=${swpath:-none}"
		echo "adapt_switch_verified=$verified"
		echo "adapt_switch_off_value=$offv adapt_switch_on_value=$onv"
		echo "adapt_switch_effect=${verdict:-untested}"
		res=NOT_FOUND
		if [ "$verified" = "1" ] && [ "$verdict" = "TRUE_BYPASS" ]; then res=FOUND_BYPASS; fi
		if [ "$verified" = "1" ] && [ "$verdict" = "PARTIAL_LIMIT" ]; then res=FOUND_LIMIT; fi
		echo "adapt_result=$res"
		echo "adapt_volt_limit=${vlimit:-none}"
		echo "adapt_proto_node=${protonode:-none}"
		echo "adapt_batt_temp=$B/temp"
		echo "adapt_cpu_zone_types=${cpu:-none}"
		echo "adapt_true_bypass_now=$tb"
	} >> "$OUT"
}

snapshot()
{
	while read -r p; do
		echo "$p|$(cat "$p" 2>/dev/null | tr -d '\n' | head -c 40)"
	done < "$TMP/nodes"
}

# ---------------- probe：验证开关节点 ----------------
if [ "$MODE" = "probe" ]; then
	[ -f "$OUT" ] || : > "$OUT"
	P_SW=""
	P_ORIG=""
	P_PROP=""
	P_HIGH=""
	P_LOW=""
	NEED_RESTART=0
	restart_module()
	{
		[ "$NEED_RESTART" = "1" ] || return
		ps -ef 2>/dev/null | grep '[B]ypass_Charge.sh' >/dev/null 2>&1 || \
			nohup sh /data/adb/modules/panglu/Bypass_Charge.sh >/dev/null 2>&1 &
		NEED_RESTART=0
	}
	restore_all()
	{
		[ -n "$P_SW" ] && echo "$P_ORIG" > "$P_SW" 2>/dev/null
		P_SW=""
		[ -n "$P_PROP" ] && setprop suto.bypass_charge "$P_PROP"
		P_PROP=""
		[ -n "$P_HIGH" ] && setprop suto.bypass_charge_battery_high "$P_HIGH"
		[ -n "$P_LOW" ] && setprop suto.bypass_charge_battery_low "$P_LOW"
		P_HIGH=""
		P_LOW=""
		restart_module
	}
	trap 'restore_all' EXIT INT TERM
	awk 'BEGIN{k=1} /^== test ==/{k=0} /^== adapt ==/{k=0} k{print}' "$OUT" > "$OUT.t" 2>/dev/null && mv "$OUT.t" "$OUT"
	echo "== test ==" >> "$OUT"
	on=$(cat $U/online 2>/dev/null)
	ibt=$(num "$(cat $B/temp 2>/dev/null)")
	if [ "$on" != "1" ]; then
		echo "TEST SKIP reason=input_offline（请插着充电线再验证节点）" >> "$OUT"
		rm -rf "$TMP" 2>/dev/null
		emit_adapt 0 "$(guess_switch)" input_offline 0 1
		echo "$OUT"
		exit 0
	fi
	if [ "$ibt" -gt 380 ]; then
		echo "TEST SKIP reason=battery_hot temp=$ibt（超过 38℃，为安全起见不验证）" >> "$OUT"
		rm -rf "$TMP" 2>/dev/null
		emit_adapt 0 "$(guess_switch)" battery_hot 0 1
		echo "$OUT"
		exit 0
	fi

	MOD_RUN=0
	ps -ef 2>/dev/null | grep '[B]ypass_Charge.sh' >/dev/null 2>&1 && MOD_RUN=1
	swpath=$(guess_switch)
	SW_OFF=$(node_off_value "$swpath")
	SW_ON=$(node_on_value "$swpath")
	echo "TEST start module_running=$MOD_RUN node=${swpath:-none} off=$SW_OFF on=$SW_ON ibat_before=$(cat $B/current_now 2>/dev/null) $(tsnap)" >> "$OUT"

	if [ "$MOD_RUN" = "1" ]; then
		# 模块接管中：用模块自己的旁路开关切换，不直接写节点
		# 注意：电量落在 恢复下限~进入旁路上限 之间时，模块按迟滞保持原状态，不会因 prop=Y 立刻进旁路，
		# 这里临时把上限压到当前电量以下（测完恢复），并等待节点真正变成 0 才算进入旁路态
		mp=$(getprop suto.bypass_charge)
		mh=$(getprop suto.bypass_charge_battery_high)
		ml=$(getprop suto.bypass_charge_battery_low)
		cap=$(num "$(cat $B/capacity 2>/dev/null)")
		sw_init=$(cat "$swpath" 2>/dev/null)
		P_PROP=$mp
		if [ "$cap" -lt "$(num "$mh")" ]; then
			nvh=$((cap - 1))
			nvl=$(num "$ml")
			[ "$nvh" -le "$nvl" ] && nvl=$((nvh - 1))
			[ "$nvl" -lt 65 ] && nvl=65
			[ "$nvh" -le "$nvl" ] && nvh=$((nvl + 1))
			P_HIGH=$mh
			P_LOW=$ml
			setprop suto.bypass_charge_battery_high "$nvh"
			setprop suto.bypass_charge_battery_low "$nvl"
			echo "TEST temp_threshold high=$nvh low=$nvl (原 high=$mh low=$ml cap=$cap)" >> "$OUT"
		fi
		setprop suto.bypass_charge Y
		w=0
		while [ "$w" -lt 22 ]; do
			[ "$(cat "$swpath" 2>/dev/null)" = "$SW_OFF" ] && break
			sleep 1
			w=$((w + 1))
		done
		sw_off=$(cat "$swpath" 2>/dev/null)
		ib_off=$(sample_peak)
		st_off=$(cat $B/status 2>/dev/null)
		vb_off=$(cat $U/voltage_now 2>/dev/null)
		setprop suto.bypass_charge N
		w=0
		while [ "$w" -lt 16 ]; do
			[ "$(cat "$swpath" 2>/dev/null)" = "$SW_ON" ] && break
			sleep 1
			w=$((w + 1))
		done
		sw_on=$(cat "$swpath" 2>/dev/null)
		ib_on=$(sample_peak)
		st_on=$(cat $B/status 2>/dev/null)
		vb_on=$(cat $U/voltage_now 2>/dev/null)
		# 恢复阈值与开关属性
		setprop suto.bypass_charge_battery_high "$mh"
		setprop suto.bypass_charge_battery_low "$ml"
		setprop suto.bypass_charge "$mp"
		P_HIGH=""
		P_LOW=""
		P_PROP=""
		# 让最终状态与阈值一致：低于进入上限时，用户预期是充电态（恢复值按节点推断）
		if [ "$cap" -lt "$(num "$mh")" ] && [ "$(cat "$swpath" 2>/dev/null)" != "$SW_ON" ]; then
			setprop suto.bypass_charge_battery_low $((cap + 1))
			setprop suto.bypass_charge_battery_high $((cap + 2))
			sleep 12
			setprop suto.bypass_charge_battery_high "$mh"
			setprop suto.bypass_charge_battery_low "$ml"
			sleep 4
		fi
		ib_bk=$(sample_peak)
		echo "TEST bypass_on  ibat=$ib_off status=$st_off vbus=$vb_off sw=$sw_off $(tsnap)" >> "$OUT"
		echo "TEST bypass_off ibat=$ib_on status=$st_on vbus=$vb_on sw=$sw_on $(tsnap)" >> "$OUT"
		echo "TEST restored prop=$mp ibat=$ib_bk status=$(cat $B/status 2>/dev/null) sw=$(cat "$swpath" 2>/dev/null) sw_at_start=$sw_init $(tsnap)" >> "$OUT"
		ofl=$(abs "$ib_off")
		onl=$(abs "$ib_on")
		verdict=NO_EFFECT
		if [ "$sw_off" != "$SW_OFF" ] || [ "$sw_on" != "$SW_ON" ]; then
			verdict=STATE_NOT_REACHED
		elif [ "$onl" -lt 80 ]; then
			verdict=INSUFFICIENT_CURRENT
		elif [ "$ofl" -le 120 ] || [ $((ofl * 10)) -le $((onl * 5)) ]; then
			verdict=TRUE_BYPASS
		elif [ $((ofl * 10)) -le $((onl * 8)) ]; then
			verdict=PARTIAL_LIMIT
		fi
		restore=0
		final_sw=$(cat "$swpath" 2>/dev/null)
		if [ "$cap" -ge "$(num "$mh")" ]; then
			[ "$final_sw" = "$SW_OFF" ] && restore=1
		else
			[ "$final_sw" = "$SW_ON" ] && restore=1
		fi
		echo "TEST result verdict=$verdict restore_ok=$restore $(tsnap)" >> "$OUT"
		# v71：当前节点被固件忽略（写"停"无效果）→ 自动扫描候选池，命中即固化并重启模块脚本
		# 注意：扫描前必须停掉模块脚本——其插电循环每秒写回 SWITCH_ON，会干扰候选验证
		if [ "$verdict" = "STATE_NOT_REACHED" ] || [ "$verdict" = "NO_EFFECT" ] || [ "$verdict" = "INSUFFICIENT_CURRENT" ]; then
			echo "TEST candidates_scan start base_ibat=$ib_on" >> "$OUT"
			pkill -f '[B]ypass_Charge.sh' 2>/dev/null
			NEED_RESTART=1
			sleep 1
			if scan_switch "$swpath" "$(abs "$ib_on")"; then
				echo "TEST candidates_scan hit node=$SCAN_FOUND_NODE off=$SCAN_FOUND_OFF on=$SCAN_FOUND_ON" >> "$OUT"
				emit_adapt 1 "$SCAN_FOUND_NODE" "TRUE_BYPASS" "$SCAN_FOUND_OFF" "$SCAN_FOUND_ON"
				restart_module
				echo "$OUT"
				exit 0
			fi
			echo "TEST candidates_scan no_effective_node" >> "$OUT"
			restart_module
		fi
		rm -rf "$TMP" 2>/dev/null
		emit_adapt 1 "$swpath" "$verdict" "${SW_OFF:-0}" "${SW_ON:-1}"
		echo "$OUT"
		exit 0
	fi

	# 模块未运行（陌生机型常见）：对候选节点做受控写测试，trap 保证写回原值
	tried=0
	best=""
	bestv=""
	for f in $(switch_candidates); do
		[ "$tried" -ge 3 ] && break
		orig=$(cat "$f" 2>/dev/null | tr -d '\n' | head -c 4)
		case "$orig" in 0|1) ;; *) continue ;; esac
		tried=$((tried + 1))
		P_SW=$f
		P_ORIG=$orig
		echo "TEST $f begin orig=$orig" >> "$OUT"
		if [ "$orig" = "0" ]; then
			echo 1 > "$f" 2>/dev/null
			sleep 4
			ib_on=$(sample_peak)
		else
			ib_on=$(sample_peak)
		fi
		echo 0 > "$f" 2>/dev/null
		sleep 5
		ibo=$(sample_peak)
		sto=$(cat $B/status 2>/dev/null)
		ono=$(cat $U/online 2>/dev/null)
		vbo=$(cat $U/voltage_now 2>/dev/null)
		echo "$orig" > "$f" 2>/dev/null
		P_SW=""
		sleep 3
		rv=$(cat "$f" 2>/dev/null | tr -d '\n' | head -c 4)
		ibr=$(sample_peak)
		ofl=$(abs "$ibo")
		onl=$(abs "$ib_on")
		verdict=NO_EFFECT
		if [ "$ono" = "0" ]; then
			verdict=INPUT_CUT
		elif [ "$onl" -lt 80 ]; then
			verdict=INSUFFICIENT_CURRENT
		elif [ "$ofl" -le 120 ] || [ $((ofl * 10)) -le $((onl * 5)) ]; then
			verdict=TRUE_BYPASS
		elif [ $((ofl * 10)) -le $((onl * 8)) ]; then
			verdict=PARTIAL_LIMIT
		fi
		restore=0
		[ "$rv" = "$orig" ] && restore=1
		echo "TEST $f on_ibat=$ib_on off_ibat=$ibo off_status=$sto off_online=$ono off_vbus=$vbo verdict=$verdict restore_value=$rv restore_ok=$restore $(tsnap)" >> "$OUT"
		if [ "$verdict" = "TRUE_BYPASS" ] && [ "$restore" = "1" ]; then
			best=$f
			bestv=TRUE_BYPASS
			break
		fi
		if [ -z "$best" ] && [ "$verdict" != "NO_EFFECT" ]; then
			best=$f
			bestv=$verdict
		fi
		[ "$verdict" = "INPUT_CUT" ] && break
	done
	restore_all
	rm -rf "$TMP" 2>/dev/null
	echo "TEST done tried=$tried best=${best:-none} verdict=${bestv:-none} $(tsnap)" >> "$OUT"
	if [ -n "$best" ]; then
		emit_adapt 1 "$best" "$bestv" 0 1
	else
		emit_adapt 0 "$swpath" not_verified 0 1
	fi
	echo "$OUT"
	exit 0
fi

# ---------------- base：记录基线 ----------------
if [ "$MODE" = "base" ]; then
	: > "$BASEFILE"
	{
		echo "base_time=$(date '+%F %T')"
		echo "base_online=$(cat $U/online 2>/dev/null)"
		echo "base_vbus=$(cat $U/voltage_now 2>/dev/null)"
		echo "base_ibat=$(cat $B/current_now 2>/dev/null)"
		echo "base_sw=$(cat $SWF 2>/dev/null)"
		echo "base_cap=$(cat $B/capacity 2>/dev/null)"
		snapshot
	} >> "$BASEFILE"
	rm -rf "$TMP" 2>/dev/null
	echo "$BASEFILE"
	exit 0
fi

# ---------------- after：对比 + 清单 ----------------
log() { echo "$@" >> "$OUT"; }
: > "$OUT"

log "# panglu detect $(date '+%F %T')"
log "model=$(getprop ro.product.model) brand=$(getprop ro.product.brand) device=$(getprop ro.product.device)"
log "rom=$(getprop ro.build.display.id) release=$(getprop ro.build.version.release) sdk=$(getprop ro.build.version.sdk)"
log "kernel=$(uname -r)"
log "ksu=$(ksud --version 2>/dev/null | head -1)"
log "module=$(grep '^version=' /data/adb/modules/panglu/module.prop 2>/dev/null)"

log "== baseline =="
if [ -f "$BASEFILE" ]; then
	sed -n '1,6p' "$BASEFILE" >> "$OUT"
else
	log "WARN 缺少基线文件（未先执行 base 模式）"
fi

log "== diff =="
changed=0
total=0
while read -r p; do
	total=$((total + 1))
	bv=""
	[ -f "$BASEFILE" ] && bv=$(grep -F "$p|" "$BASEFILE" 2>/dev/null | head -1 | cut -d'|' -f2-)
	av=$(cat "$p" 2>/dev/null | tr -d '\n' | head -c 40)
	tag=NODE
	case "$p" in
		*charging_enable*|*charge_enable*|*input_suspend*|*charge_disable*|*stop_charge*|*mmi_charging*) tag=SWITCH ;;
	esac
	case "$p" in
		*online*|*status*|*real_type*|*fast_chg_type*|*protocol_type*|*usb/type*) tag=PROTO ;;
	esac
	if [ -z "$bv" ]; then
		log "$tag NEW $p=$av"
	elif [ "$bv" = "$av" ]; then
		log "$tag SAME $p=$av"
	else
		changed=$((changed + 1))
		log "$tag CHANGED $p $bv -> $av"
	fi
done < "$TMP/nodes"
log "changed_nodes=$changed total_nodes=$total"
rm -rf "$TMP" 2>/dev/null

log "== state =="
log "usb_online=$(cat $U/online 2>/dev/null) vbus=$(cat $U/voltage_now 2>/dev/null) vin=$(cat $U/input_current_now 2>/dev/null) real_type=$(cat $U/real_type 2>/dev/null) pd_active=$(cat $U/pd_active 2>/dev/null) pd_vmax=$(cat $U/pd_voltage_max 2>/dev/null) qc_type=$(cat $U/quick_charge_type 2>/dev/null) vmax_limit=$(cat $U/voltage_max_limit 2>/dev/null)"
if [ -f /sys/class/oplus_chg/usb/fast_chg_type ]; then
	log "fast_chg_type=$(cat /sys/class/oplus_chg/usb/fast_chg_type 2>/dev/null) protocol_type=$(cat /sys/class/oplus_chg/common/protocol_type 2>/dev/null) charge_technology=$(cat /sys/class/oplus_chg/battery/charge_technology 2>/dev/null) adapter_power=$(cat /sys/class/oplus_chg/common/adapter_power 2>/dev/null)"
fi
log "bat_status=$(cat $B/status 2>/dev/null) bat_cur=$(cat $B/current_now 2>/dev/null) cap=$(cat $B/capacity 2>/dev/null) temp=$(cat $B/temp 2>/dev/null) vbat=$(cat $B/voltage_now 2>/dev/null)"
log "ce=$(cat $B/charging_enabled 2>/dev/null) input_suspend=$(cat $B/input_suspend 2>/dev/null) mmi=$(cat /sys/class/oplus_chg/battery/mmi_charging_enable 2>/dev/null)"

log "== power_supply =="
for d in /sys/class/power_supply/*; do
	[ -d "$d" ] && log "$(basename $d)"
done

log "== battery_nodes =="
for f in $B/*; do
	[ -f "$f" ] && log "$(ls -l "$f" 2>/dev/null | cut -c1-10) $(basename $f)=$(cat "$f" 2>/dev/null | head -c 48)"
done

log "== usb_nodes =="
for f in $U/*; do
	[ -f "$f" ] && log "$(ls -l "$f" 2>/dev/null | cut -c1-10) $(basename $f)=$(cat "$f" 2>/dev/null | head -c 48)"
done

log "== qcom_battery =="
ls -l /sys/class/qcom-battery 2>/dev/null >> "$OUT"

log "== oplus_chg =="
for d in /sys/class/oplus_chg/*; do
	[ -d "$d" ] && log "$(basename $d): $(ls $d 2>/dev/null | tr '\n' ' ')"
done

log "== switch_candidates =="
for f in $(switch_candidates); do
	log "$(ls -l "$f" 2>/dev/null | cut -c1-10) $f=$(cat "$f" 2>/dev/null | head -c 24)"
done
find /sys/devices -maxdepth 10 \( -name '*charging_enable*' -o -name '*charge_enable*' -o -name '*input_suspend*' -o -name '*charge_disable*' -o -name '*stop_charge*' -o -name '*batt_slate*' -o -name '*store_mode*' -o -name '*mmi_charging*' \) 2>/dev/null | while read f; do
	[ -f "$f" ] && log "$(ls -l "$f" 2>/dev/null | cut -c1-10) $f=$(cat "$f" 2>/dev/null | head -c 24)"
done

log "== current_candidates =="
for d in /sys/class/power_supply/* /sys/class/qcom-battery; do
	for f in "$d"/*; do
		bn=$(basename "$f" 2>/dev/null)
		case "$bn" in
			*charge_current*|*input_current_limit*|*restrict_cur*|*constant_charge_current*|fcc*)
				log "$(ls -l "$f" 2>/dev/null | cut -c1-10) $f=$(cat "$f" 2>/dev/null | head -c 24)" ;;
		esac
	done
done
find /sys/devices -maxdepth 10 \( -name '*charge_current*' -o -name '*input_current_limit*' -o -name '*restrict_cur*' -o -name '*constant_charge_current*' -o -name 'fcc*' \) 2>/dev/null | while read f; do
	[ -f "$f" ] && log "$(ls -l "$f" 2>/dev/null | cut -c1-10) $f=$(cat "$f" 2>/dev/null | head -c 24)"
done

log "== thermal_cpu =="
log "battery_temp=$(cat $B/temp 2>/dev/null)"
for z in /sys/class/thermal/thermal_zone*; do
	t=$(cat $z/type 2>/dev/null)
	v=$(cat $z/temp 2>/dev/null)
	case "$v" in ''|*[!0-9]*) continue;; esac
	if [ "$v" -lt 15000 ] || [ "$v" -gt 120000 ]; then
		continue
	fi
	log "$(basename $z) $t=$v"
done

emit_adapt 0 "$(guess_switch)" untested 0 1

log "== end =="
echo "$OUT"
