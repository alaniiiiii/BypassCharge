#!/system/bin/sh
# 只读检测报告：不写任何节点，仅采集机型/节点/状态信息
# 用法: detect.sh（建议插着充电线运行一次即可）
OUT_DIR=/sdcard/Download
[ -d "$OUT_DIR" ] || OUT_DIR=/data/local/tmp
OUT="$OUT_DIR/panglu_report.txt"
: > "$OUT"
log() { echo "$@" >> "$OUT"; }

log "# panglu detect $(date '+%F %T')"
log "model=$(getprop ro.product.model) brand=$(getprop ro.product.brand) device=$(getprop ro.product.device)"
log "rom=$(getprop ro.build.display.id) release=$(getprop ro.build.version.release) sdk=$(getprop ro.build.version.sdk)"
log "kernel=$(uname -r)"
log "ksu=$(ksud --version 2>/dev/null | head -1)"
log "module=$(grep '^version=' /data/adb/modules/panglu/module.prop 2>/dev/null)"

U=/sys/class/power_supply/usb
B=/sys/class/power_supply/battery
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
