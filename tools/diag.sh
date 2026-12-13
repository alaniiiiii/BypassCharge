#!/system/bin/sh
# 诊断报告收集（只读，不停充、不写任何节点）
MODDIR=/data/adb/modules/panglu
OUT=/data/local/tmp/panglu_diag.txt
U=/sys/class/power_supply/usb
B=/sys/class/power_supply/battery
{
echo "=== Panglu 诊断报告 ==="
echo "date: $(date '+%Y-%m-%d %H:%M:%S')"
echo "device: $(getprop ro.product.model) / Android $(getprop ro.build.version.release) (SDK $(getprop ro.build.version.sdk))"
echo
echo "=== 模块版本 ==="
grep -E '^(version|versionCode)=' "$MODDIR/module.prop" 2>&1 || echo "module.prop 不可读"
echo
echo "=== 机型画像（profile 行） ==="
P=$(grep -a 'profile:' "$MODDIR/service.log" 2>/dev/null | tail -3)
if [ -n "$P" ]; then echo "$P"; else echo "无 profile 行（脚本可能未运行过 v66+）"; fi
echo
echo "=== service.log 尾部 40 行 ==="
tail -n 40 "$MODDIR/service.log" 2>&1 || echo "service.log 不存在"
echo
echo "=== 运行环境自检 ==="
sh "$MODDIR/tools/mount_check.sh" 2>&1
echo
echo "=== 关键节点当前值 ==="
echo "usb/online=$(cat $U/online 2>/dev/null)"
echo "usb/voltage_now=$(cat $U/voltage_now 2>/dev/null)"
echo "usb/pd_voltage_max=$(cat $U/pd_voltage_max 2>/dev/null || echo 无此节点)"
echo "usb/voltage_max_limit=$(cat $U/voltage_max_limit 2>/dev/null || echo 无此节点)"
echo "usb/voltage_max=$(cat $U/voltage_max 2>/dev/null || echo 无此节点)"
echo "usb/real_type=$(cat $U/real_type 2>/dev/null)"
echo "battery/capacity=$(cat $B/capacity 2>/dev/null)"
echo "oplus_chg: $([ -d /sys/class/oplus_chg ] && echo 存在 || echo 无)"
echo
echo "=== settings.conf ==="
cat "$MODDIR/settings.conf" 2>&1 || echo "settings.conf 不存在"
echo
echo "=== 模块目录 ==="
ls -la "$MODDIR" 2>&1 | head -20
} > "$OUT" 2>&1
echo "$OUT"
