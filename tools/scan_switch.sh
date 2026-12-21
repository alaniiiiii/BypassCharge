#!/system/bin/sh
# 旁路开关节点候选池扫描（v71）：逐个写"停充值"→观察电池电流→确认停充生效→恢复→固化 switch.conf
# 被 Bypass_Charge.sh（旁路停充失效时自动降级）与 detect.sh（手动检测验证）共用。
# 调用约定：SCAN_MODDIR=模块目录；scan_switch <失效节点> <充电态基线|ibat|>；成功返回 0，
# 结果在 SCAN_FOUND_NODE / SCAN_FOUND_OFF / SCAN_FOUND_ON，并固化 $SCAN_MODDIR/switch.conf。
SCAN_MODDIR=${SCAN_MODDIR:-/data/adb/modules/panglu}
SCAN_B=/sys/class/power_supply/battery
SCAN_U=/sys/class/power_supply/usb
# 扫描中断恢复锁：写候选前记录节点与原值，恢复后清除；
# 若扫描进程中途被杀，scan_recover 会在下次启动/拔线时把节点写回原值
SCAN_LOCK=$SCAN_MODDIR/scan.lock
scan_lock_write(){ { echo "node=$1"; echo "orig=$2"; } > $SCAN_LOCK 2>/dev/null; }
scan_lock_clear(){ rm -f $SCAN_LOCK 2>/dev/null; }
# 恢复保险（v72）：被试节点停留在停充值（上次扫描被打断）→ 写回原值
scan_recover(){
	[ -f $SCAN_LOCK ] || return 0
	ln=$(grep -a 'node=' $SCAN_LOCK 2>/dev/null | cut -d= -f2-)
	og=$(grep -a 'orig=' $SCAN_LOCK 2>/dev/null | cut -d= -f2-)
	if [ -n "$ln" ] && [ -w "$ln" ] && [ -n "$og" ]; then
		echo "$og" > $ln 2>/dev/null
		scan_log "recover $ln -> $og（上次扫描被打断）"
	fi
	scan_lock_clear
	return 0
}

scan_log(){ echo "$(date '+%m-%d %H:%M:%S') scan: $*" >> $SCAN_MODDIR/service.log 2>/dev/null; }
scan_abs(){ a=$1; case "$a" in ''|*[!0-9-]*) a=0 ;; esac; [ "$a" -lt 0 ] && a=$((0-a)); echo "$a"; }
# 连续采样 3 秒取 |ibat| 峰值（mA），抵抗瞬态抖动
scan_peak(){ m=0; mv=0; i=0; while [ $i -lt 3 ]; do v=$(cat $SCAN_B/current_now 2>/dev/null); av=$(scan_abs "$v"); case "$av" in ''|*[!0-9]*) av=0 ;; esac; [ "$av" -gt "$m" ] && { m=$av; mv=$v; }; i=$((i+1)); sleep 1; done; echo "$mv"; }
# 停充效果分级（v74）：echo 3=输入被切断(online=0，危险不固化) 2=真停充(|ibat|≤120mA)
#                        1=仅限流(降为基线一半) 0=无效
# 缺陷④修复：online=0 不再一律当"无效"，单独分级，避免与 detect.sh 的 INPUT_CUT 判定矛盾
scan_check(){
	onl=$(cat $SCAN_U/online 2>/dev/null)
	[ "$onl" = "1" ] || { echo 3; return; }
	ib=$(scan_abs "$(scan_peak)")
	case "$ib" in ''|*[!0-9]*) ib=0 ;; esac
	[ "$ib" -le 120 ] && { echo 2; return; }
	case "$1" in ''|0) echo 0; return ;; esac
	[ "$ib" -le $(( $1 / 2 )) ] && { echo 1; return; }
	echo 0
}
# 内置候选池（可写节点，按家族常见度排序；device.conf 的 SWITCH_POOL 可覆盖）
# 缺陷⑦：sysfs 的 /sys/class/... 与 /sys/devices/... 常为同一节点，用 -ef 判同 inode 去重
scan_pool(){
	if [ -n "$SWITCH_POOL" ]; then echo "$SWITCH_POOL"; return; fi
	seen=""
	for f in \
		/sys/class/oplus_chg/battery/mmi_charging_enable \
		/sys/devices/virtual/oplus_chg/battery/mmi_charging_enable \
		/sys/class/power_supply/battery/charging_enabled \
		/sys/class/power_supply/battery/battery_charging_enabled \
		/sys/class/power_supply/battery/charge_disable \
		/sys/class/qcom-battery/restrict_chg \
		/sys/class/power_supply/battery/charge_control_limit
	do
		[ -w "$f" ] || continue
		dup=0
		for s in $seen; do [ "$f" -ef "$s" ] 2>/dev/null && { dup=1; break; }; done
		[ "$dup" = "1" ] && continue
		seen="$seen $f"
		echo "$f"
	done
}
# 单节点验证：按节点类型构造停充值序列，逐值写→观察→恢复
# 返回：0=无效 1=仅限流 2=真停充 3=输入被切断（found 变量仅在 2 时有效）
scan_try_node(){
	f=$1; base_peak=$2
	orig=$(cat "$f" 2>/dev/null | tr -d '\n\t ')
	case "$orig" in ''|*[!0-9]*) return 0 ;; esac
	case "$f" in
		*charge_control_limit*)
			mx=$(cat "${f%/*}/charge_control_limit_max" 2>/dev/null)
			case "$mx" in ''|*[!0-9]*) mx=0 ;; esac
			stops="0 $mx" ;;
		*restrict_chg*) stops="1 0" ;;
		*) stops="0 1" ;;
	esac
	rtl=0
	for sv in $stops; do
		[ "$sv" = "$orig" ] && continue
		echo "$sv" > "$f" 2>/dev/null || continue
		scan_lock_write "$f" "$orig"
		sleep 3
		lv=$(scan_check "$base_peak")
		if [ "$lv" = "1" ] || [ "$lv" = "2" ]; then
			# 缓降复判（v72）：部分充电 IC 写停后电流缓降，再等 2 秒复判一次，避免有效节点漏判
			# 缺陷⑤：复判仍走 scan_peak 峰值采样，抗瞬态抖动
			sleep 2
			lv=$(scan_check "$base_peak")
		fi
		if [ "$lv" = "2" ]; then
			echo "$orig" > "$f" 2>/dev/null
			scan_lock_clear
			sleep 1
			scan_log "hit node=$f off=$sv on=$orig（真停充）"
			SCAN_FOUND_NODE=$f; SCAN_FOUND_OFF=$sv; SCAN_FOUND_ON=$orig
			rtl=2
			break
		elif [ "$lv" = "1" ]; then
			# 仅限流不停充：不固化（避免"旁路开了还在慢慢充"），记录后继续
			scan_log "partial node=$f off=$sv orig=$orig（仅限流，不固化）"
			rtl=1
		elif [ "$lv" = "3" ]; then
			# 缺陷④：输入被切断（online=0）——该节点会切断整路输入，不是旁路，禁止固化。
			# 明确置 rtl=3 并终止该节点，避免残留上一次循环的 rtl=1 被误记为"仅限流"
			scan_log "input_cut node=$f off=$sv orig=$orig（切断输入，终止该节点验证）"
			rtl=3
			break
		fi
		echo "$orig" > "$f" 2>/dev/null
		scan_lock_clear
		sleep 1
	done
	return $rtl
}
# 主入口：遍历候选池（跳过失效节点），真停充命中即固化
scan_switch(){
	bad=$1; bp=$2
	case "$bp" in ''|*[!0-9]*) bp=0 ;; esac
	SCAN_FOUND_NODE=""; SCAN_FOUND_OFF=""; SCAN_FOUND_ON=""
	partial=""
	for f in $(scan_pool); do
		[ "$f" = "$bad" ] && continue
		scan_log "try $f"
		scan_try_node "$f" "$bp"
		lv=$?
		if [ "$lv" = "2" ]; then
			{
				echo "sw_node=$SCAN_FOUND_NODE"
				echo "sw_off=$SCAN_FOUND_OFF"
				echo "sw_on=$SCAN_FOUND_ON"
			} > $SCAN_MODDIR/switch.conf
			scan_log "saved switch.conf"
			return 0
		fi
		[ "$lv" = "1" ] && partial="$partial $f"
		[ "$lv" = "3" ] && scan_log "skip $f（输入被切断，非旁路节点）"
	done
	[ -n "$partial" ] && scan_log "only_partial:${partial}（未固化）"
	scan_log "no effective switch node"
	return 1
}

# v85: 在 9V 旁路态验证 restrict_chg 是否为真停充节点（时机：电压已≥8V、模块已停充）。
# 与真机成功验证条件一致，避免 v84 在"满电 5V 刚恢复充电"的低基线态误判。
# 流程：临时恢复充电制造基线 → 写 restrict_chg=1 → scan_check 判真停充 → 恢复。
# 命中则固化 switch.conf（sw_off=1/sw_on=0），并把旧默认节点写回充电态
# （让 restrict_chg 成为唯一停充控制点，避免双节点冲突）；未通过则恢复原状。
# 返回 0=命中（SCAN_FOUND_* 有效）；1=跳过/未通过。
probe_restrict_chg(){
	RV=/sys/class/qcom-battery/restrict_chg
	[ -f "$SCAN_MODDIR/switch.conf" ] && return 1   # 已有固化节点：不重复验证
	[ -w "$RV" ] || return 1                        # 节点不存在/不可写：跳过
	onl=$(cat $SCAN_U/online 2>/dev/null)
	[ "$onl" = "1" ] || return 1                    # 未插电：无法测基线
	DEF=$SWITCH_NODE
	[ -n "$DEF" ] && [ -w "$DEF" ] || return 1
	def_orig=$(cat "$DEF" 2>/dev/null | tr -d '\n\t ')
	def_on=$SWITCH_ON                               # 默认节点的"恢复充电"值
	r_orig=$(cat "$RV" 2>/dev/null | tr -d '\n\t ')
	case "$r_orig" in ''|*[!0-9]*) r_orig=0 ;; esac
	# 制造充电基线：默认节点恢复充电 + restrict 放开
	echo "$def_on" > "$DEF" 2>/dev/null
	echo 0 > "$RV" 2>/dev/null
	sleep 3
	bp=$(scan_abs "$(scan_peak)")
	case "$bp" in ''|*[!0-9]*) bp=0 ;; esac
	if [ "$bp" -lt 200 ]; then
		echo "$def_orig" > "$DEF" 2>/dev/null
		echo "$r_orig" > "$RV" 2>/dev/null
		scan_log "probe: 基线电流不足(${bp}mA)，跳过 restrict_chg 验证"
		return 1
	fi
	# 写 restrict_chg=1 停充，验证真停充（|ibat|≤120mA 且 online=1）
	echo 1 > "$RV" 2>/dev/null
	scan_lock_write "$RV" 0
	sleep 3
	lv=$(scan_check "$bp")
	scan_lock_clear
	if [ "$lv" = "2" ]; then
		# 命中：默认节点写回充电态，restrict_chg 成为唯一停充点
		echo "$def_on" > "$DEF" 2>/dev/null
		{
			echo "sw_node=$RV"
			echo "sw_off=1"
			echo "sw_on=0"
		} > "$SCAN_MODDIR/switch.conf"
		SCAN_FOUND_NODE=$RV; SCAN_FOUND_OFF=1; SCAN_FOUND_ON=0
		scan_log "probe: restrict_chg 真停充(baseline=${bp}mA)，固化为默认节点"
		return 0
	fi
	echo "$def_orig" > "$DEF" 2>/dev/null
	echo "$r_orig" > "$RV" 2>/dev/null
	scan_log "probe: restrict_chg 未通过(lv=$lv, baseline=${bp}mA)，保持默认节点"
	return 1
}
