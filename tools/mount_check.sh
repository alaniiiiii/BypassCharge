#!/system/bin/sh
# 旁路充电 - 运行环境自检（模块目录 / WebUI 资源 / 挂载 / 节点可读性）
# 输出约定：以 [OK] [FAIL] [..] 开头的行会被 WebUI 解析，末行 RESULT=OK|FAIL

M=/data/adb/modules/panglu
FAILN=0

line(){ echo "$1"; }
ok(){ line "[OK] $1"; }
bad(){ line "[FAIL] $1"; FAILN=$((FAILN+1)); }
note(){ line "[..] $1"; }

line "# 旁路充电 自检 $(date '+%Y-%m-%d %H:%M:%S')"
line "# 内核 $(uname -r 2>/dev/null) / 系统 $(getprop ro.build.version.release 2>/dev/null)"
line "# Shell uid=$(id -u 2>/dev/null) 用户=$(id -un 2>/dev/null)"
line ""

# 1. 模块目录
if [ -d "$M" ]; then
	info=$(ls -ld "$M" 2>/dev/null | awk '{print $1" "$3":"$4}')
	ok "模块目录 $M 可见（$info）"
else
	bad "模块目录 $M 不存在或不可读 —— 模块未装好/被禁用/挂载异常"
fi

# 2. 禁用/移除/跳过挂载标记
FLAGS=""
for f in disable remove skip_mount; do
	[ -e "$M/$f" ] && FLAGS="$FLAGS $f"
done
if [ -z "$FLAGS" ]; then
	ok "无 disable / remove / skip_mount 标记"
else
	bad "存在标记文件:$FLAGS（会导致模块或挂载不生效）"
fi

# 3. webroot 资源（白屏的直接原因）
if [ -d "$M/webroot" ]; then
	ok "webroot 目录存在"
else
	bad "webroot 目录缺失 —— 打开 WebUI 会白屏"
fi
for f in index.html; do
	p="$M/webroot/$f"
	if [ -s "$p" ]; then
		ok "webroot/$f 可读（$(wc -c < "$p" 2>/dev/null | tr -d ' ') 字节）"
	else
		bad "webroot/$f 缺失或为空 —— 会白屏或加载失败"
	fi
done

# 4. 运行所需文件
for f in module.prop settings.conf service.sh Bypass_Charge.sh tools/detect.sh; do
	p="$M/$f"
	if [ -s "$p" ]; then
		ok "$f 可读（$(wc -c < "$p" 2>/dev/null | tr -d ' ') 字节）"
	else
		bad "$f 缺失或为空"
	fi
done

# 5. 版本号
VER=$(sed -n 's/^version=//p' "$M/module.prop" 2>/dev/null | head -1 | tr -d '\r')
case "$VER" in
	'') bad "读不到 module.prop 的 version（页面会显示“未读到磁盘版本”）" ;;
	*)  ok "module.prop version=$VER" ;;
esac

# 6. 挂载层
if mount 2>/dev/null | grep -q " /data/adb/modules "; then
	note "检测到 /data/adb/modules 挂载层（第三方挂载方案）："
	mount 2>/dev/null | grep " /data/adb/modules " | head -3 | sed 's/^/[..]   /'
else
	ok "/data/adb/modules 无额外挂载层（常规情况正常）"
fi
OV=$(mount 2>/dev/null | grep -i panglu | head -3)
[ -n "$OV" ] && { note "panglu 相关挂载:"; echo "$OV" | sed 's/^/[..]   /'; }

# 7. 数据节点（决定页面是否显示 —）
SYSOK=0
for p in /sys/class/power_supply/usb/online /sys/class/power_supply/battery/capacity; do
	if [ -r "$p" ]; then
		SYSOK=1
		ok "节点可读 $p = $(cat "$p" 2>/dev/null)"
	else
		note "节点不可读 $p"
	fi
done
[ "$SYSOK" = 0 ] && bad "充电/电量节点都读不到 —— 页面数据会全显示 —"

# 7.5 PD 画像（家族 / 合同电压 / 重协商能力）
if [ -r "/sys/class/power_supply/usb/pd_voltage_max" ]; then
	ONL=$(cat /sys/class/power_supply/usb/online 2>/dev/null)
	case "$ONL" in ''|*[!0-9]*) ONL=0 ;; esac
	PDV=$(cat /sys/class/power_supply/usb/pd_voltage_max 2>/dev/null)
	case "$PDV" in ''|*[!0-9]*) PDV=0 ;; esac
	if [ "$ONL" != "1" ]; then
		note "PD 机型 qcom_mmi：当前未插线，合同 ${PDV}µV 属正常（无 PD 会话），插线后由看门狗重协商"
	elif [ "$PDV" -ge 6000000 ]; then
		ok "PD 机型 qcom_mmi：合同 ${PDV}µV（高压档正常）"
	else
		bad "PD 合同卡低压档（${PDV}µV）—— 高功耗会兜不住，后台脚本会自动重协商"
	fi
	if [ -e /sys/class/power_supply/usb/voltage_max_limit ]; then
		[ -w /sys/class/power_supply/usb/voltage_max_limit ] \
			&& ok "voltage_max_limit 可写（=$(cat /sys/class/power_supply/usb/voltage_max_limit 2>/dev/null)）—— 支持合同重请求" \
			|| note "voltage_max_limit 只读 —— 重协商策略不可用"
	fi
elif [ -d /sys/class/oplus_chg ]; then
	ok "PD 机型 oplus（voocphy，无合同节点；9V 档以 usb/voltage_now 反映）"
else
	note "未识别 PD 合同节点（generic 家族，仅监控）—— 新机型可写 device.conf 覆盖"
fi

# 7.6 固化开关（v71 候选池扫描产物：默认节点被固件忽略时自动找到的可用节点）
if [ -f "$M/switch.conf" ]; then
	sn=$(grep -a 'sw_node=' "$M/switch.conf" 2>/dev/null | cut -d= -f2-)
	so=$(grep -a 'sw_off=' "$M/switch.conf" 2>/dev/null | cut -d= -f2-)
	if [ -n "$sn" ]; then
		ok "固化开关 switch.conf：node=$sn off=$so（默认节点失效时扫描所得）"
	else
		bad "switch.conf 存在但读不到节点"
	fi
fi

# 8. 后台脚本
# v83：/proc 逐进程 cat 在进程多的机型上极慢（1.16 实测 10.2s / 967 进程），
# 改用 pgrep（无 pgrep 时回退 grep -l）；匹配模式用 [.] 避免命中自身命令行
RUN=0
if command -v pgrep >/dev/null 2>&1; then
	pgrep -f '[B]ypass_Charge[.]sh' >/dev/null 2>&1 && RUN=1
else
	grep -ls 'Bypass_Charge[.]sh' /proc/[0-9]*/cmdline 2>/dev/null | head -1 | grep -q . && RUN=1
fi
if [ "$RUN" = 1 ]; then
	ok "Bypass_Charge.sh 正在运行"
else
	note "Bypass_Charge.sh 未运行（旁路开关关闭或刚开机时属正常）"
fi

line ""
if [ "$FAILN" -eq 0 ]; then
	line "RESULT=OK"
else
	line "RESULT=FAIL count=$FAILN"
fi
# 始终 0 退出：WebUI 侧按 RESULT 行判定，避免非 0 退出码导致部分管理器丢弃输出
exit 0
