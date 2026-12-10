#!/system/bin/sh
# 只读差分检测：30 秒采样窗口（每秒 1 帧）+ 一次节点清单
# 期间请拔掉充电线再重新插上，用于观察哪些节点随事件跳变；全程不写任何节点
OUT_DIR=/sdcard/Download
[ -d "$OUT_DIR" ] || OUT_DIR=/data/local/tmp
OUT="$OUT_DIR/panglu_report.txt"
: > "$OUT"
log() { echo "$@" >> "$OUT"; }

U=/sys/class/power_supply/usb
B=/sys/class/power_supply/battery
SECS=30
T0=$(date +%s)

log "# panglu detect $(date '+%F %T')"
log "model=$(getprop ro.product.model) brand=$(getprop ro.product.brand) device=$(getprop ro.product.device)"
log "rom=$(getprop ro.build.display.id) release=$(getprop ro.build.version.release) sdk=$(getprop ro.build.version.sdk)"
log "kernel=$(uname -r)"
log "ksu=$(ksud --version 2>/dev/null | head -1)"
log "module=$(grep '^version=' /data/adb/modules/panglu/module.prop 2>/dev/null)"

TMP=/data/local/tmp/panglu_s.$$
mkdir -p "$TMP" 2>/dev/null || TMP=/data/local/tmp
: > "$TMP/nodes"
add() { [ -f "$1" ] && echo "$1" >> "$TMP/nodes"; }

# 关键状态节点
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

# 浅层候选开关/限流节点（不走 find /sys/devices，避免符号链接成环）
for d in /sys/class/power_supply/* /sys/class/qcom-battery; do
	for f in "$d"/*; do
		bn=$(basename "$f" 2>/dev/null)
		case "$bn" in
			*charging_enable*|*charge_enable*|*input_suspend*|*charge_disable*|*stop_charge*|*mmi_charging*|*charge_current*|*input_current_limit*|*restrict_cur*|*constant_charge_current*|fcc*) add "$f" ;;
		esac
	done
done
sort -u "$TMP/nodes" > "$TMP/nodes.u" 2>/dev/null && mv "$TMP/nodes.u" "$TMP/nodes"

cnt=$(wc -l < "$TMP/nodes")
SWF=/sys/class/power_supply/battery/charging_enabled
[ -f /sys/class/oplus_chg/battery/mmi_charging_enable ] && SWF=/sys/class/oplus_chg/battery/mmi_charging_enable
log "== sample =="
log "sample_start=$(date '+%T') window=${SECS}s fast=~2.5/s snapshot=3s nodes=$cnt sw_node=$SWF"
log "采样期间请拔掉充电线，再重新插上（可重复；全程只读，不写任何节点）"
i=1
while [ "$i" -le "$cnt" ]; do : > "$TMP/v$i"; i=$((i + 1)); done
: > "$TMP/fast"

st=$(date +%s)
sc=0
lastsnap=-1
while : ; do
	el=$(( $(date +%s) - st ))
	[ "$el" -ge "$SECS" ] && break
	on=$(cat $U/online 2>/dev/null)
	sw=$(cat $SWF 2>/dev/null)
	ib=$(cat $B/current_now 2>/dev/null)
	echo "$el $on $sw $ib" >> "$TMP/fast"
	if [ "$el" != "$lastsnap" ] && [ $((el % 3)) -eq 0 ]; then
		lastsnap=$el
		sc=$((sc + 1))
		n=1
		while read -r p; do
			v=$(cat "$p" 2>/dev/null | tr -d '\n' | head -c 24)
			echo "$v" >> "$TMP/v$n"
			n=$((n + 1))
		done < "$TMP/nodes"
		log "frame n=$sc t=${el}s online=$on vbus=$(cat $U/voltage_now 2>/dev/null) ibat=$ib cc=$(cat $B/charge_counter 2>/dev/null) sw=$sw"
	fi
	sleep 0.2 2>/dev/null || sleep 1
done
log "sample_end=$(date '+%T') fast_samples=$(wc -l < "$TMP/fast")"

log "== sample_events =="
prev=""
prevsw=""
ev=0
evsw=0
while read -r el o s i; do
	if [ -n "$prev" ] && [ "$o" != "$prev" ]; then
		ev=$((ev + 1))
		log "EVENT online $prev->$o at t=${el}s"
	fi
	prev="$o"
	if [ -n "$prevsw" ] && [ "$s" != "$prevsw" ]; then
		evsw=$((evsw + 1))
		log "EVENT sw $prevsw->$s at t=${el}s"
	fi
	prevsw="$s"
done < "$TMP/fast"
[ "$ev" -eq 0 ] && log "EVENT none：窗口内 online 无变化（拔插未发生，或太快没采到）"

log "== sample_changes =="
changed=0
n=1
while read -r p; do
	f="$TMP/v$n"
	u=$(sort -u "$f" 2>/dev/null | wc -l)
	if [ "$u" -gt 1 ]; then
		case "$p" in
			*charging_enable*|*charge_enable*|*input_suspend*|*charge_disable*|*stop_charge*|*mmi_charging*|*online*|*status*|*real_type*|*fast_chg_type*|*protocol_type*)
				changed=$((changed + 1))
				vals=$(sort -u "$f" 2>/dev/null | tr '\n' ',' | sed 's/,$//')
				log "SWITCH_CHANGED[$u] $p values=$vals first=$(head -1 "$f" 2>/dev/null) last=$(tail -1 "$f" 2>/dev/null)" ;;
		esac
	fi
	n=$((n + 1))
done < "$TMP/nodes"
n=1
while read -r p; do
	f="$TMP/v$n"
	u=$(sort -u "$f" 2>/dev/null | wc -l)
	if [ "$u" -gt 1 ]; then
		case "$p" in
			*charging_enable*|*charge_enable*|*input_suspend*|*charge_disable*|*stop_charge*|*mmi_charging*|*online*|*status*|*real_type*|*fast_chg_type*|*protocol_type*) ;;
			*)
				vals=$(sort -u "$f" 2>/dev/null | tr '\n' ',' | sed 's/,$//')
				log "DRIFT_CHANGED[$u] $p values=$vals" ;;
		esac
	fi
	n=$((n + 1))
done < "$TMP/nodes"
online_u=$(cut -d' ' -f2 "$TMP/fast" 2>/dev/null | sort -u | tr '\n' ',' | sed 's/,$//')
sw_u=$(cut -d' ' -f3 "$TMP/fast" 2>/dev/null | sort -u | tr '\n' ',' | sed 's/,$//')
log "online_seq_values=$online_u sw_seq_values=$sw_u switch_changed=$changed total_nodes=$cnt"
if [ "$ev" -eq 0 ]; then
	log "WARN 未检测到拔插事件（online 全程=$(cat $U/online 2>/dev/null)）：请重新检测，并在 30 秒内拔线→再插线"
fi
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
for d in /sys/class/power_supply/*; do
	for f in "$d"/*; do
		bn=$(basename "$f" 2>/dev/null)
		case "$bn" in
			*charging_enable*|*charge_enable*|*input_suspend*|*charge_disable*|*stop_charge*|*batt_slate*|*store_mode*|*mmi_charging*)
				log "$(ls -l "$f" 2>/dev/null | cut -c1-10) $f=$(cat "$f" 2>/dev/null | head -c 24)" ;;
		esac
	done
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
for z in /sys/class/thermal/thermal_zone*; do
	t=$(cat $z/type 2>/dev/null)
	v=$(cat $z/temp 2>/dev/null)
	case "$v" in ''|*[!0-9]*) continue;; esac
	if [ "$v" -lt 15000 ] || [ "$v" -gt 120000 ]; then
		continue
	fi
	case "$t" in *usr|cpu*) log "$(basename $z) $t=$v";; esac
done

log "== end =="
log "elapsed_total=$(( $(date +%s) - T0 ))s"
echo "$OUT"
