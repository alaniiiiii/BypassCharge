#!/system/bin/sh
# 旁路检测（两段式，全程只读，不写任何节点）
#   detect.sh base  -> 记录充电基线快照（约 1~2 秒）
#   detect.sh after -> 与基线逐节点对比 + 生成节点清单（约 15 秒）
OUT_DIR=/sdcard/Download
[ -d "$OUT_DIR" ] || OUT_DIR=/data/local/tmp
OUT="$OUT_DIR/panglu_report.txt"
BASEFILE=/data/local/tmp/panglu_base.txt
MODE=${1:-after}

U=/sys/class/power_supply/usb
B=/sys/class/power_supply/battery
SWF=$B/charging_enabled
[ -f /sys/class/oplus_chg/battery/mmi_charging_enable ] && SWF=/sys/class/oplus_chg/battery/mmi_charging_enable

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

snapshot()
{
	while read -r p; do
		echo "$p|$(cat "$p" 2>/dev/null | tr -d '\n' | head -c 40)"
	done < "$TMP/nodes"
}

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
	log "WARN 缺少基线文件（未先执行 base 模式），以下对比可能不完整"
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
		*charging_enable*|*charge_enable*|*input_suspend*|*charge_disable*|*stop_charge*|*mmi_charging*|*online*|*status*|*real_type*|*fast_chg_type*|*protocol_type*) tag=SWITCH ;;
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
echo "$OUT"
