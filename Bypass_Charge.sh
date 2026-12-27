#!/system/bin/sh
MODDIR=${0%/*}
U_PS=/sys/class/power_supply/usb
# 充电开关节点：OPPO/一加私有节点优先，高通 pmic_glink 机型回退 charging_enabled
# 两者语义一致：1=正常充电，0=停止充电（适配器直供主板，真旁路）
if [ -f /sys/class/oplus_chg/battery/mmi_charging_enable ]; then
	MMI_CHG_FILE=/sys/class/oplus_chg/battery/mmi_charging_enable
elif [ -f /sys/class/power_supply/battery/charging_enabled ]; then
	MMI_CHG_FILE=/sys/class/power_supply/battery/charging_enabled
else
	MMI_CHG_FILE=""
fi

# ===================== 机型画像层（profile）=====================
# 逻辑层（状态机/看门狗）不直接摸节点路径，一律走画像变量与策略调度：
#   PD_FAMILY      驱动家族标识（日志 / WebUI 自检显示用）
#   PDV_NODE       合同电压节点；留空 = 该机型无合同节点（看门狗跳过，走电压看门狗）
#   RENEG_STYLE    重协商策略：qcom_limit（limit 降升跳变）| charge_kick（断充重握手）| none（仅监控）
#   PDV_MIN_OK     合同电压低于此值（µV）视为卡低压档
#   VLIMIT_TARGET  重协商目标上限（µV）
# 新增机型 = 加一个 case 块；或把同名变量写入 $MODDIR/device.conf 覆盖（示例见 device.conf.example）
PD_FAMILY=generic
PDV_NODE=""
RENEG_STYLE=none
PDV_MIN_OK=6000000
VLIMIT_TARGET=9000000
case "$MMI_CHG_FILE" in
	*/oplus_chg/*)
		# OPPO/一加 voocphy：无独立合同节点，9V 档位反映在 usb/voltage_now；
		# 驱动 voltage_max 恒报 5V 不可信（9V 能力恒定）；重协商=断充重握手
		PD_FAMILY=oplus
		RENEG_STYLE=charge_kick
		;;
	*)
		if [ -e "$U_PS/pd_voltage_max" ]; then
			# 高通 smb/schg PD：pd_voltage_max 即合同电压；voltage_max_limit 降升跳变触发重请求
			PD_FAMILY=qcom_mmi
			PDV_NODE=$U_PS/pd_voltage_max
			RENEG_STYLE=qcom_limit
		fi
		;;
esac
# 用户覆盖：device.conf 存在才加载，同名变量即覆盖内置画像（新机型推荐方式）
[ -f "$MODDIR/device.conf" ] && . "$MODDIR/device.conf"
# 候选池扫描库：旁路停充失效时自动降级换节点（v71），device.conf 的 SWITCH_POOL 可覆盖候选
[ -f "$MODDIR/tools/scan_switch.sh" ] && . "$MODDIR/tools/scan_switch.sh"
# 停充开关节点：默认家族节点；switch.conf 为扫描固化的有效节点（node/off/on），
# 固化节点已消失（固件更新）则回退默认，由运行时确认逻辑重新扫描
# v85：device.conf（第44行先加载）可覆盖 SWITCH_NODE/OFF/ON——用 := 只在未设置时给默认值，
# 修复此前"device.conf 手写节点被这里无条件覆盖、导致适配无法生效"的缺陷。
: ${SWITCH_NODE:=$MMI_CHG_FILE}
: ${SWITCH_OFF:=0}
: ${SWITCH_ON:=1}
# 若 device.conf 覆盖了 SWITCH_NODE，主充电开关 MMI_CHG_FILE 同步指向它，保证 charge_start/stop 一致
MMI_CHG_FILE=$SWITCH_NODE
if [ -f "$MODDIR/switch.conf" ]; then
	sw_node=""; sw_off=""; sw_on=""
	. "$MODDIR/switch.conf"
	if [ -n "$sw_node" ] && [ -w "$sw_node" ]; then
		SWITCH_NODE=$sw_node
		# v88：switch.conf 固化节点同步回 MMI_CHG_FILE，保证"无家族默认节点、仅靠
		# 检测报告写入的 switch.conf 适配"的机型也能通过启动检查与 option=3 判定
		MMI_CHG_FILE=$SWITCH_NODE
		case "$sw_off" in ''|*[!0-9]*) sw_off=0 ;; esac
		case "$sw_on" in ''|*[!0-9]*) sw_on=1 ;; esac
		SWITCH_OFF=$sw_off
		SWITCH_ON=$sw_on
	fi
fi
# PD 相关节点（device.conf 同名变量可覆盖）
# v88：改用 := 保留 device.conf 覆盖值（此前无条件赋值会盖掉自定义节点）
: ${VOLT_MAX_LIMIT:=$U_PS/voltage_max_limit}
: ${VOLT_MAX:=$U_PS/voltage_max}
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
# v80：当前电池温度（0.1℃），日志统一带温度便于排查系统温控影响
tnow() { cat /sys/class/power_supply/battery/temp 2>/dev/null; }
BYPASS_STATE=""
# charge_kick 失败后的重试冷却（秒）。一次 kick 尝试：ON 等 12s + OFF 后补判 6s ≈ 18s。
# v85：10s 冷却（此前 20s）——真机 1.17 卡 4.6V 时连续 3 次 fail 才升 9V，
# 20s 冷却使总耗时过长；10s 让重试更紧凑，配合温度门禁（≥38℃跳过）与 OFF 补判 6s 防过频。
# 允许 device.conf 覆盖（device.conf 先于此处加载，:= 只在未设置时赋默认值）
: ${KICK_COOLDOWN:=10}
# v87：电池温度滞回门禁（独立于系统温控，适配已去除 mi_thermald / 系统温控的机型）
# 单位 0.1℃：≥THERMAL_STOP(43.0℃) 强制切旁路停充；≤THERMAL_RESUME(35.0℃) 解除；
# 中间区间保持原状态（滞回防抖）。温度优先于电量区间控制。允许 device.conf 覆盖。
# v89：恢复阈值 38.0→33.0℃（扩大滞回），并修复 UNBLOCK 时未清空 BYPASS_STATE 的缺陷；
# v90：恢复阈值 33.0→35.0℃（33℃ 降温偏慢，缩短冷却等待；43℃ 停充不变，滞回 8℃）。
: ${THERMAL_STOP:=430}
: ${THERMAL_RESUME:=350}
THERMAL_BLOCK=0
# v90：记录上次生效的电量阈值，检测 WebUI 实时改动后重判 BYPASS_STATE
LAST_LOW=""
LAST_HIGH=""
KICK_LAST=0
RENEG_LAST=0
RENEG_FAIL=0
PDV_FAKE_LOGGED=0
DRAIN_TICKS=0
RECOVER_LAST=0
CHG_LOW_TICKS=0
CHG_KICK_LAST=0
TICK_N=0
STOP_FAIL_N=0
SCAN_LAST=0
SWITCH_SCAN_DONE=""
# v84：restrict_chg 启动优先验证只做一次（首次插拔周期），拔线后重置
RESTRICT_PROBE_DONE=""
# v77：PD PHY select_pdo 直选 9V 合同（PM8150B 实测：写 "<src_cap_id> 2" 旁路态可升 9V）
PD_SEL=""; PD_SRCCAP=""; PD_PDO2=""
PD_SEL_LAST=0
PD_SEL_FAIL=0
PD_9V_LOCKED=0
# 启动时发现一次 PD PHY 节点并缓存（find 约 0.14s，不在每个 tick 重复）
{
	_d=$(find /sys/devices -name select_pdo 2>/dev/null | head -1)
	if [ -n "$_d" ]; then
		PD_SEL=$_d
		PD_DIR=${_d%/*}
		[ -r "$PD_DIR/src_cap_id" ] && PD_SRCCAP=$PD_DIR/src_cap_id
		[ -r "$PD_DIR/pdo2" ] && PD_PDO2=$PD_DIR/pdo2
	fi
}
# 9V 踢眠：充电后重新握手/触发 PD 升档，在电压升到 8V+ 的瞬间切断充电，
# 适配器合同停在高压档，实现 9V 旁路。参数 1 表示即使已在 6.5V 以上也强制重握手
# 高通 PD 机型：先把 voltage_max_limit 压到 9V，否则默认会一直停在 5V 档
# 本口能否协商到 8V 以上（9V/PPS 高档）
# 7V PPS / 5V 固定档机型（如 K20 Pro）既等不到升档，断充重握手也只会白充
# 本口能否协商到 8V 以上（9V/PPS 高档）；按画像家族判断
can_9v()
{
	case "$PD_FAMILY" in
		oplus) return 0 ;;
		qcom_mmi)
			VM=`cat $VOLT_MAX 2>/dev/null`
			case "$VM" in ''|*[!0-9]*) VM=0 ;; esac
			# 读不到上限时按可升压处理，保持旧机型行为
			[ "$VM" -eq 0 ] && return 0
			[ "$VM" -ge 8000000 ] && return 0
			return 1 ;;
		*) return 0 ;;
	esac
}
# PD 合同卡 5V 时强制重新协商。实测（PM8150B/K20 Pro）：
# 只在充电态下、且 voltage_max_limit 值真实变化才触发驱动重新请求合同——
# 恒写 9000000（值不变）无效，只开充电也无效，19:11 插拔后因此永久卡 5V。
# 做法：先开充 → limit 降再升做一次跳变。60 秒节流，连续 3 次失败本插次放弃，
# 插拔（外层循环 else 分支）后重置。
reneg_pd()
{
	# v87：温控锁定时禁止重协商（reneg_pd 会写 SWITCH_ON 恢复充电，高温下会继续升温）
	[ "$THERMAL_BLOCK" = "1" ] && return
	[ "$RENEG_FAIL" -ge 3 ] && return
	NOW=`date +%s`
	case "$NOW" in ''|*[!0-9]*) NOW=0 ;; esac
	[ $((NOW - RENEG_LAST)) -lt 60 ] && return
	RENEG_LAST=$NOW
	RENEG_FAIL=$((RENEG_FAIL+1))
	# 实测（PM8150B）：充电稳定约 10 秒后，limit 必须发生真实"降→升"跳变
	# 才会驱动重新请求合同——恒写同值、只升不降、充电太短均无效（19:11 插拔
	# 后单次升写即失败，19:25 降→升成功拉回 8.78V）。
	echo "$SWITCH_ON" > $SWITCH_NODE 2>/dev/null
	sleep 10
	echo "$VLIMIT_TARGET" > $VOLT_MAX_LIMIT 2>/dev/null
	sleep 1
	PDV=`cat $PDV_NODE 2>/dev/null`
	case "$PDV" in ''|*[!0-9]*) PDV=0 ;; esac
	if [ "$PDV" -ge "$PDV_MIN_OK" ]; then
		echo "$(date '+%m-%d %H:%M:%S') reneg#$RENEG_FAIL ok(up) pdvmax=$PDV temp=$(tnow)" >> $MODDIR/service.log
		return
	fi
	echo 5000000 > $VOLT_MAX_LIMIT 2>/dev/null
	sleep 2
	echo "$VLIMIT_TARGET" > $VOLT_MAX_LIMIT 2>/dev/null
	# 轮询等合同回升（实测升档在 UP 写入后 1 秒内完成）
	w=0
	PDV=0
	while [ $w -lt 8 ]; do
		sleep 1
		PDV=`cat $PDV_NODE 2>/dev/null`
		case "$PDV" in ''|*[!0-9]*) PDV=0 ;; esac
		[ "$PDV" -ge "$PDV_MIN_OK" ] && break
		w=$((w+1))
	done
	echo "$(date '+%m-%d %H:%M:%S') reneg#$RENEG_FAIL pdvmax=$PDV temp=$(tnow)" >> $MODDIR/service.log
}
# 合同看门狗：读 PDV_NODE，卡低压→按策略重协商；正常→清失败计数并保持 limit 目标档
pd_watchdog()
{
	# smb5 类：保持 limit 在目标档（节点缺失/只读则跳过；值不变不写，避免无谓 IO）
	if [ -n "$VOLT_MAX_LIMIT" ] && [ -w "$VOLT_MAX_LIMIT" ]; then
		[ "$(cat $VOLT_MAX_LIMIT 2>/dev/null)" == "$VLIMIT_TARGET" ] || echo "$VLIMIT_TARGET" > $VOLT_MAX_LIMIT 2>/dev/null
	fi
	# 合同看门狗：只信 PDV_NODE（协商结果）；无该节点的机型跳过，走电压看门狗
	[ -n "$PDV_NODE" ] || return
	# v75 修复 #2：HVDCP/QC 适配器上 pd_voltage_max 是假合同节点（恒报 5V，不反映真实电压档），
	# 会导致"合同卡低压"误判 + 无限重协商（issue #2，K20 Pro Premium real_type=USB_HVDCP_3）。
	# 识别到 QC 适配器时停用合同看门狗，改由旁路态电压看门狗（voltage_now）兜底。
	RT=$(cat $U_PS/real_type 2>/dev/null)
	case "$RT" in
		*HVDCP*|*QC*|*QC3*|*QC2*)
			[ "$PDV_FAKE_LOGGED" = "1" ] || { echo "$(date '+%m-%d %H:%M:%S') pd_watchdog: real_type=$RT 为 QC/HVDCP 适配器，pd_voltage_max 不可信，停用合同看门狗" >> $MODDIR/service.log; PDV_FAKE_LOGGED=1; }
			return 0 ;;
	esac
	PDV=`cat $PDV_NODE 2>/dev/null`
	case "$PDV" in ''|*[!0-9]*) PDV=0 ;; esac
	if [ "$PDV" -gt 0 ] && [ "$PDV" -lt "$PDV_MIN_OK" ]; then
		[ "$RENEG_STYLE" != "none" ] && reneg_pd
	fi
	# v76：移除"读到高压即清零 RENEG_FAIL"的逻辑。真机（issue #2）证明该清零会被
	# reneg_pd 写 limit 跳变造成的 pd_voltage_max 瞬时高压触发，使"3 次失败放弃"失效、
	# 无限重协商。现 RENEG_FAIL 本插次内只增不减，达 3 次后停止，仅拔线时重置（符合原设计意图）。
}
# 断充重握手策略主体（charge_kick，SVOOC/voocphy 机型）
kick_handshake()
{
	# 本口升不到 8V（7V PPS / 5V 固定档）时只会白充一段电，不动作
	can_9v || return
	# v79：温度门禁——电池 ≥38℃ 时不重握手，避免短冷却下频繁握手发热/卡死 voocphy
	read KTEMP < /sys/class/power_supply/battery/temp 2>/dev/null
	case "$KTEMP" in ''|*[!0-9]*) KTEMP=0 ;; esac
	if [ "$KTEMP" -ge 380 ]; then
		echo "$(date '+%m-%d %H:%M:%S') kick: skip（电池温度 ${KTEMP}≥380，暂不重握手）" >> $MODDIR/service.log
		return
	fi
	echo "$SWITCH_ON" > $SWITCH_NODE
	w=0
	while [ $w -lt 12 ]; do
		sleep 1
		read KICKV < $VOLT_NOW 2>/dev/null
		case "$KICKV" in ''|*[!0-9]*) KICKV=0 ;; esac
		[ "$KICKV" -ge 8000000 ] && break
		w=$((w+1))
	done
	echo "$SWITCH_OFF" > $SWITCH_NODE
	# v78：成功也记日志（此前只有失败日志，无法判断何时/几次才升上 9V）
	# v81：OFF 后轮询等 9V 延迟建立（原固定 sleep 3 会漏判）。真机 9V 常在 OFF 后 4~5s 升起。
	# v85：窗口 8s→6s（真机延迟多在 4~5s，6s 足够覆盖），配合 KICK_COOLDOWN 10s 缩短重试周期。
	if [ "$w" -ge 12 ]; then
		w2=0
		KICKV2=0
		while [ $w2 -lt 6 ]; do
			sleep 1
			read KICKV2 < $VOLT_NOW 2>/dev/null
			case "$KICKV2" in ''|*[!0-9]*) KICKV2=0 ;; esac
			[ "$KICKV2" -ge 8000000 ] && break
			w2=$((w2+1))
		done
		if [ "$KICKV2" -ge 8000000 ]; then
			echo "$(date '+%m-%d %H:%M:%S') kick: OK ${KICKV2}µV after OFF+$((w2+1))s（延迟建立）→ 旁路9V temp=$(tnow)" >> $MODDIR/service.log
		else
			echo "$(date '+%m-%d %H:%M:%S') kick: fail still ${KICKV}µV (ON 12s+OFF 6s), retry in ${KICK_COOLDOWN}s temp=$(tnow)" >> $MODDIR/service.log
		fi
	else
		echo "$(date '+%m-%d %H:%M:%S') kick: OK ${KICKV}µV after $((w+1))s → 旁路9V temp=$(tnow)" >> $MODDIR/service.log
	fi
}
# v77：直接选 PD 合同 PDO 升 9V（qcom_mmi/PM8150B 实测有效）
# 背景：常规 reneg_pd 写 voltage_max_limit=9000000 在本机无效（只改设备侧上限，
# 不主动请求适配器换档）。真机证明写 PD PHY 的 select_pdo="<src_cap_id> 2" 可在
# 旁路态把合同从 5V 切到 PDO2(9V)，且电池电流仍近 0（真旁路保持）。
# src_cap_id 动态读节点，PDO2 电压需核对为 9V（不同适配器 PDO 顺序不同）。
pd_select_9v()
{
	[ -n "$PD_SEL" ] && [ -w "$PD_SEL" ] || return 1
	[ -n "$PD_SRCCAP" ] || return 1
	[ "$PD_SEL_FAIL" -ge 3 ] && return 1
	NOW=`date +%s`
	case "$NOW" in ''|*[!0-9]*) NOW=0 ;; esac
	[ $((NOW - PD_SEL_LAST)) -lt 60 ] && return 1
	PD_SEL_LAST=$NOW
	# 核对 PDO2 是否为 9V：pdo2 原始 32 位，电压在 bit10-19，单位 50mV
	if [ -n "$PD_PDO2" ]; then
		P2=`cat $PD_PDO2 2>/dev/null`
		case "$P2" in ''|*[!0-9a-fA-F]*) P2=0 ;; esac
		# 十六进制转十进制后取 (v>>10)&0x3FF * 50mV；sh 用 printf 转
		P2DEC=$((16#$P2)) 2>/dev/null || P2DEC=0
		P2MV=$(( ((P2DEC >> 10) & 0x3FF) * 50 )) 2>/dev/null || P2MV=0
		# 非 9V 档（允许 8.5~9.5V）则放弃，避免选错档位
		if [ "$P2MV" -lt 8500 ] || [ "$P2MV" -gt 9500 ]; then
			echo "$(date '+%m-%d %H:%M:%S') pd_select: PDO2=${P2MV}mV 非9V档，跳过 temp=$(tnow)" >> $MODDIR/service.log
			PD_SEL_FAIL=3
			return 1
		fi
	fi
	SCID=$(cat $PD_SRCCAP 2>/dev/null | tr -d '\r\n')
	case "$SCID" in ''|*[!0-9]*) return 1 ;; esac
	# 关键：旁路态下先确保停充开关为 OFF（真实旁路），再请求 9V
	echo "$SWITCH_OFF" > $SWITCH_NODE 2>/dev/null
	echo "$SCID 2" > $PD_SEL 2>/dev/null || { PD_SEL_FAIL=$((PD_SEL_FAIL+1)); return 1; }
	# 轮询等合同升到 9V（pd_voltage_max ≥ 8.5V）
	w=0
	OK=0
	while [ $w -lt 8 ]; do
		sleep 1
		PV=$(cat $U_PS/pd_voltage_max 2>/dev/null)
		case "$PV" in ''|*[!0-9]*) PV=0 ;; esac
		if [ "$PV" -ge 8500000 ]; then OK=1; break; fi
		w=$((w+1))
	done
	if [ "$OK" = "1" ]; then
		PD_SEL_FAIL=0
		PD_9V_LOCKED=1
		echo "$(date '+%m-%d %H:%M:%S') pd_select: OK src=$SCID pdo=2 pdv=$PV（旁路9V）temp=$(tnow)" >> $MODDIR/service.log
		return 0
	fi
	PD_SEL_FAIL=$((PD_SEL_FAIL+1))
	echo "$(date '+%m-%d %H:%M:%S') pd_select: fail#$PD_SEL_FAIL src=$SCID pdv=$PV temp=$(tnow)" >> $MODDIR/service.log
	# 失败回退：写回 5V 合同，避免停在不确定档位
	echo "$SCID 1" > $PD_SEL 2>/dev/null
	return 1
}
# 重协商调度：所有「拉回高压档」动作的唯一入口，按画像策略分发
kick_9v()
{
	NOW=`date +%s`
	case "$NOW" in ''|*[!0-9]*) NOW=0 ;; esac
	[ $((NOW - KICK_LAST)) -lt "$KICK_COOLDOWN" ] && return
	KICK_LAST=$NOW
	case "$RENEG_STYLE" in
		qcom_limit) reneg_pd ;;
		charge_kick) kick_handshake ;;
		*) echo "$(date '+%m-%d %H:%M:%S') reneg: family=$PD_FAMILY 无策略，仅记录" >> $MODDIR/service.log ;;
	esac
}
bypass_tick()
{
	pd_watchdog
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

	# v90：检测 WebUI 实时修改电量阈值（setprop），立即清空 BYPASS_STATE 让状态机按新阈值重判。
	# 此前迟滞状态机在 LOW~HIGH 中间区间沿用旧状态，导致"改了阈值不生效、必须重启"的长期缺陷。
	# 首次进入（LAST_LOW 为空）只记录不刷日志；温控锁定在下方仍优先覆盖 BYPASS_STATE。
	if [ "$LOW" != "$LAST_LOW" ] || [ "$HIGH" != "$LAST_HIGH" ]; then
		BYPASS_STATE=""
		if [ -n "$LAST_LOW" ]; then
			echo "$(date '+%m-%d %H:%M:%S') cfg: 阈值变更 low=$LOW high=$HIGH cap=$CAP，重判旁路状态 temp=$(tnow)" >> $MODDIR/service.log
		fi
		LAST_LOW=$LOW
		LAST_HIGH=$HIGH
	fi

	# v87：电池温度滞回门禁——独立于系统温控，温度优先于电量区间控制
	# 每 tick 读实时温度（安全相关，不用 5-tick 缓存），响应延迟 ≤2 秒
	# ≥THERMAL_STOP(430=43.0℃) 进入停充锁定；≤THERMAL_RESUME(350=35.0℃) 解除；
	# 中间区间保持原 THERMAL_BLOCK 状态（滞回防抖），边沿触发写日志避免刷屏
	read TTEMP < /sys/class/power_supply/battery/temp 2>/dev/null
	case "$TTEMP" in ''|*[!0-9]*) TTEMP=0 ;; esac
	TEMP=$TTEMP
	if [ "$TTEMP" -ge "$THERMAL_STOP" ]; then
		if [ "$THERMAL_BLOCK" != "1" ]; then
			THERMAL_BLOCK=1
			echo "$(date '+%m-%d %H:%M:%S') thermal: BLOCK ${TTEMP}≥${THERMAL_STOP} 强制停充切旁路 cap=$CAP temp=$(tnow)" >> $MODDIR/service.log
		fi
	elif [ "$TTEMP" -le "$THERMAL_RESUME" ]; then
		if [ "$THERMAL_BLOCK" = "1" ]; then
			THERMAL_BLOCK=0
			# v89：清空被温控锁定期间强制写入的 BYPASS_STATE="bypass"，
			# 使下方电量状态机能按当前电量重新判定。否则电量落在 LOW~HIGH 中间区间时
			# 状态机"保持原状态"，会永久停在旁路不恢复充电（实测 27℃/67% 复现）。
			BYPASS_STATE=""
			echo "$(date '+%m-%d %H:%M:%S') thermal: UNBLOCK ${TTEMP}≤${THERMAL_RESUME} 解除温控，恢复电量区间控制 cap=$CAP temp=$(tnow)" >> $MODDIR/service.log
		fi
	fi

	# 状态机（迟滞控制）：≤下限进入充电，充到 ≥上限切旁路，中间区间保持原状态
	# 首次进入且电量低于上限时优先充电（充电态天然协商 9V）
	if [ "$CAP" -le "$LOW" ]; then
		BYPASS_STATE="charge"
	elif [ "$CAP" -ge "$HIGH" ]; then
		BYPASS_STATE="bypass"
	fi
	[ -z "$BYPASS_STATE" ] && BYPASS_STATE="charge"
	# v87：温控锁定优先于电量状态机——即使电量低于下限也强制停充（切旁路）
	[ "$THERMAL_BLOCK" = "1" ] && BYPASS_STATE="bypass"

	if [ "$BYPASS_STATE" == "charge" ]; then
		# 9V 看门狗：充电态电压持续 30 秒低于 7.5V（SVOOC 未握手/掉档）→ 按画像策略拉回 9V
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
				case "$RENEG_STYLE" in
					# qcom：充电态直接 limit 跳变重请求合同，无需断充
					qcom_limit) reneg_pd ;;
					# oplus/SVOOC：断电 3 秒重握手
					charge_kick) echo "$SWITCH_OFF" > $SWITCH_NODE; sleep 3; echo "$SWITCH_ON" > $SWITCH_NODE ;;
				esac
			fi
		fi
		charge_start
		DRAIN_TICKS=0
		return
	fi

	# 旁路态：先停充，再保证电压停在高压档
	charge_stop
	CHG_LOW_TICKS=0

	# v86：自动 probe 已废弃——9V 旁路态电池电流本就≈0，无法用电流差判定节点有效性
	# （实测 1.17 旁路态写 mmi=1 后 cur 仅 3µA，写 restrict=1 仍 0）。真旁路能力由
	# WebUI「旁路检测」通过临时压低电量阈值制造真实电流差来验证，命中后报告给出
	# switch.conf 片段，用户粘贴即适配；默认节点本身已能提供真旁路行为。

	# 9V 保持：电压掉回低压档，或电池持续放电（卡 suspend），都踢一次 9V
	read CUR < $BAT_CUR_FILE 2>/dev/null
	case "$CUR" in ''|*[!0-9]*) CUR=0 ;; esac
	# 停充生效确认（v71）：OPTION 3 且电池电流持续强负值 = 写"停"被固件忽略（如 ColorOS 16.0.5.1002
	# 忽略 mmi_charging_enable，issue #3）。连续 3 个 tick 确认后自动扫描候选池，命中即固化 switch.conf。
	if [ "$BYPASS_CHARGE_OPTION" == "3" ] && [ "$SWITCH_SCAN_DONE" != "1" ] && [ "$CUR" -lt -200 ] && [ "$TEMP" -lt 380 ]; then
		STOP_FAIL_N=$((STOP_FAIL_N+1))
		if [ "$STOP_FAIL_N" -ge 3 ]; then
			STOP_FAIL_N=0
			NOW=`date +%s`
			case "$NOW" in ''|*[!0-9]*) NOW=0 ;; esac
			if [ "$SCAN_LAST" -eq 0 ] || [ $((NOW - SCAN_LAST)) -ge 600 ]; then
				SCAN_LAST=$NOW
				echo "$(date '+%m-%d %H:%M:%S') switch_stop_fail node=$SWITCH_NODE ibat=$CUR temp=$(tnow) — 扫描候选池" >> $MODDIR/service.log
				scan_switch "$SWITCH_NODE" "$((0 - CUR))"
				if [ -n "$SCAN_FOUND_NODE" ]; then
					SWITCH_NODE=$SCAN_FOUND_NODE
					SWITCH_OFF=$SCAN_FOUND_OFF
					SWITCH_ON=$SCAN_FOUND_ON
					# v91：运行时切换节点后同步暴露给 WebUI
					setprop suto.bypass_switch_node "$SWITCH_NODE"
				else
					# 全池无效：本轮插拔周期内不再扫（10 分钟节流仍在），避免反复停充打扰
					SWITCH_SCAN_DONE=1
				fi
				charge_stop
			fi
		fi
	else
		[ "$BYPASS_CHARGE_OPTION" == "3" ] && STOP_FAIL_N=0
	fi
	# v77：已升 9V 但电压掉回 5V（适配器重协商/瞬断）→ 解锁，下轮重新请求
	if [ "$PD_9V_LOCKED" = "1" ] && [ "$VOLT" -lt 7500000 ]; then
		PD_9V_LOCKED=0
		PD_SEL_FAIL=0
	fi
	NEEDKICK=0
	DRAINKICK=0
	[ "$VOLT" -lt 7500000 ] && NEEDKICK=1
	if [ "$CUR" -gt 300 ]; then
		DRAIN_TICKS=$((DRAIN_TICKS+1))
		[ "$DRAIN_TICKS" -ge 20 ] && DRAINKICK=1
	else
		DRAIN_TICKS=0
	fi
	# v77：qcom_mmi 家族优先用 select_pdo 直选 9V 合同（真机验证旁路态有效且保持真旁路），
	# 失败再回退原 kick_9v（limit 跳变/断充重握手）
	KICKED=0
	# v87：温控锁定时不做任何 kick（kick_9v 的 charge_kick/reneg_pd 会写 SWITCH_ON 恢复充电，
	# 高温下会继续升温且无法降温）；pd_select_9v 只写 SWITCH_OFF 可安全保留以维持 9V 真旁路
	if [ "$PD_FAMILY" = "qcom_mmi" ] && [ -n "$PD_SEL" ] && [ "$PD_9V_LOCKED" != "1" ]; then
		pd_select_9v && KICKED=1
	fi
	if [ "$KICKED" != "1" ] && [ "$THERMAL_BLOCK" != "1" ]; then
		if [ "$DRAINKICK" == "1" ]; then
			kick_9v
			DRAIN_TICKS=0
		elif [ "$NEEDKICK" == "1" ]; then
			kick_9v
			DRAIN_TICKS=0
		fi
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
		if [ "$(cat $SWITCH_NODE 2>/dev/null)" != "$SWITCH_OFF" ]; then
			echo "$SWITCH_OFF" > $SWITCH_NODE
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
		if [ "$(cat $SWITCH_NODE 2>/dev/null)" != "$SWITCH_ON" ]; then
			echo "$SWITCH_ON" > $SWITCH_NODE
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
# v88：改为检查最终生效的停充节点 SWITCH_NODE（含 device.conf / switch.conf 覆盖），
# 无家族默认节点但已通过配置提供有效节点的机型不再被误退出
[ -z "$SWITCH_NODE" ] && exit 1
# 扫描中断恢复保险（v72）：上次扫描被杀可能把被试节点留在停充值，启动时写回原值
scan_recover
echo "$(date '+%m-%d %H:%M:%S') profile: family=$PD_FAMILY reneg=$RENEG_STYLE pdv=${PDV_NODE:-none} limit_target=$VLIMIT_TARGET conf=$([ -f "$MODDIR/device.conf" ] && echo loaded || echo none) switch=$SWITCH_NODE off=$SWITCH_OFF on=$SWITCH_ON fixed=$([ -f "$MODDIR/switch.conf" ] && echo Y || echo N) temp=$(tnow)" >> $MODDIR/service.log
# v91：暴露最终生效的旁路停充节点给 WebUI 显示（含 device.conf / switch.conf 覆盖）
setprop suto.bypass_switch_node "$SWITCH_NODE"
while true; do
	[ -f "$MODDIR/disable" ] && { charge_start; exit 0; }
	sleep 1
	if is_plugged; then
		# v87：插电瞬间若电池已 ≥43℃，保持停充（不写 SWITCH_ON 恢复充电），
		# 并置温控锁定，等冷却到 35℃ 再按电量区间恢复充电
		read PTEMP < /sys/class/power_supply/battery/temp 2>/dev/null
		case "$PTEMP" in ''|*[!0-9]*) PTEMP=0 ;; esac
		if [ "$PTEMP" -ge "$THERMAL_STOP" ]; then
			THERMAL_BLOCK=1
			echo "$SWITCH_OFF" > $SWITCH_NODE
			echo "$(date '+%m-%d %H:%M:%S') thermal: 插电即高温 ${PTEMP}≥${THERMAL_STOP}，保持停充 temp=$(tnow)" >> $MODDIR/service.log
		else
			echo "$SWITCH_ON" > $SWITCH_NODE
		fi
		# 插上即跑一次合同看门狗：qcom_limit 家族若合同卡 5V，会直接 limit 跳变拉回高压档
		pd_watchdog
		# 非 qcom_limit 家族：给 PD 最多 12 秒自然升档（升不到 8V 直接进旁路，
		# 由旁路态电压看门狗兜底）；qcom_limit 已由上面跳变修复，无需傻等
		if [ "$RENEG_STYLE" != "qcom_limit" ] && can_9v; then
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
		# 拔线后重置 PD 重协商计数：下次插拔允许重新尝试
		RENEG_FAIL=0
		RENEG_LAST=0
		PDV_FAKE_LOGGED=0
		# v78：拔线重置 kick 冷却，下次插线首轮立即尝试升压（加快 9V 建立）
		KICK_LAST=0
		CHG_KICK_LAST=0
		# v77：拔线后重置 PDO 升压状态，下次插线重新请求 9V
		PD_SEL_FAIL=0
		PD_9V_LOCKED=0
		# 旁路停充失效扫描状态同步重置（v71）
		STOP_FAIL_N=0
		SWITCH_SCAN_DONE=""
		# v84：拔线后允许下次插线重新验证 restrict_chg
		RESTRICT_PROBE_DONE=""
		# v87：拔线后重置温控锁定，下次插电按实时温度重新判定
		THERMAL_BLOCK=0
		# 扫描中断恢复保险（v72）：把被试节点写回原值并清锁
		scan_recover
		# 固化节点已消失则清掉 switch.conf，下次插线由确认逻辑重新扫描
		[ -n "$sw_node" ] && [ ! -w "$sw_node" ] && rm -f $MODDIR/switch.conf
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
