# 旁路充电（Panglu）

**模块介绍**：多机型 9V 真旁路充电模块。充电到设定电量后停止充电（适配器直供主板），高功耗时电压稳定在 9V 档，避免 5V 充电兜不住峰值功耗；支持 WebUI 开关旁路、设置电量区间、查看电压/电流/温度与运行环境自检。

**使用方法**：刷入模块后无需任何配置，电量充到 75%（可在 WebUI 调整，区间 65%~100%）自动进入旁路，掉到恢复下限自动恢复充电，无其他手动环节。

## 机型适配
- 支持机型自动识别（qcom PD / OPPO 一加 voocphy 等）
- 默认节点被固件忽略时，首次进入旁路会自动尝试候选节点池并记住有效节点
- 未适配机型可点 WebUI「旁路检测」生成报告；报告中的 `== adapt ==` 段会给出机型画像与有效节点，
  若判定 `adapt_result=FOUND_BYPASS`，还附带 `== switch.conf ==` 片段——把它保存为
  `/data/adb/modules/panglu/switch.conf` 并重启模块即可完成适配，无需改代码。
- 高级：也可在模块目录写 `device.conf` 覆盖 `PD_FAMILY` / `RENEG_STYLE` / `PDV_NODE` /
  `SWITCH_NODE` / `SWITCH_OFF` / `SWITCH_ON` 等字段（v85 起 `SWITCH_NODE` 覆盖真正生效）。

## 反馈问题
到 [Issues](https://github.com/alaniiiiii/BypassCharge/issues) 反馈时，请在模块 WebUI 点「诊断报告」生成并复制内容附上，可显著加快定位。