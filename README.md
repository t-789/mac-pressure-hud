# PressureHUD

macOS 贴边温度计：**收起时自动显示内存压力 / CPU / GPU 中的最大值并用颜色区分来源，鼠标悬浮展开完整面板**（内存压力 / CPU / GPU）。

收起态 —— 温度计形态，显示三项中的最高占比，自动吸附在离它最近的屏幕左边或右边：
- **绿 / 黄 / 红**：当前最高为**内存压力**（按正常 / 警告 / 紧急着色）
- **蓝色**：当前最高为 **CPU 占用**
- **紫色**：当前最高为 **GPU 占用**

![收起态](shots/hud-strip.png)

压力进入告警区间会自动变为橙色 / 红色（下图 76% 橙色，数值为模拟）：

![收起态-警告](shots/hud-strip-hot.png)

悬浮展开 —— 三列读数：

![展开态](shots/hud-panel.png)

## 交互

| 动作 | 效果 |
|---|---|
| **鼠标悬浮** | 展开完整面板 |
| **鼠标移开** | 0.3 秒后自动收起 |
| **单击** | 固定展开（再点一次取消固定，可离开鼠标查看） |
| **拖拽** | 移动位置；松手自动吸附到**离得最近**的那一侧（左/右） |
| **右键** | 展开/收起刷新频率、固定展开、详情行、全屏之上显示、移到另一侧、退出 |

温度计上的两条刻度线是 **70%** 和 **88%** 两个告警阈值——彩色分区从它们之间穿过时，颜色也跟着变。

## 刷新频率（自适应省电）

| 状态 | 默认 | 可选 |
|---|---|---|
| 收起（温度计） | **5 秒** | 2 / 5 / 10 / 30 秒 |
| 展开（面板） | **2 秒** | 0.5 / 1 / 2 / 5 秒 |

切换状态时定时器会自动重建。另外**展开的瞬间会立刻取一次样**，所以悬浮上去不会看到空面板或旧数值。

还有一层省电：**窗口被完全遮挡或息屏时直接停止采样**，没有任何唤醒。

实测（收起态 5s 刷新，15 秒窗口）：

```
CPU: 约 0.01% 单核        phys_footprint: 16 MB
```

## 数据来源

全部是公开 API，不需要 root、不需要屏幕录制、不需要辅助功能、不需要任何 TCC 弹窗：

| 指标 | 来源 |
|---|---|
| 内存压力 % | `100 - sysctl("kern.memorystatus_level")` |
| 压力状态（着色依据） | `sysctl("kern.memorystatus_vm_pressure_level")` → 1 正常 / 2 警告 / 4 紧急 |
| 内存已用 | `host_statistics64(HOST_VM_INFO64)`，wired + compressed + app |
| 压缩内存 / 交换区 | `compressor_page_count` / `sysctl("vm.swapusage")` |
| CPU | `host_statistics(HOST_CPU_LOAD_INFO)` 两次采样求差值 |
| GPU | IOKit `IOAccelerator` → `PerformanceStatistics["Device Utilization %"]` |

**关于内存压力这个数**：`kern.memorystatus_level` 是**内核自己算的可用内存百分比**（不是简单空闲内存），比 `(wired + 压缩) / 总量` 更保守——本机实测前者约 45%，后者约 42.3%。压力百分比取它的补数，而**颜色**严格用内核的 `vm_pressure_level` 判定，以官方口径为准。

**关于 GPU**：`IOAccelerator` 是非公开接口。用户态可读、无需 root，但不保证跨 macOS 版本稳定；读不到时显示 `—`。AMD 显卡上 `Device Utilization %` 可能不存在，代码已降级到 `Renderer Utilization %`。想要更权威的 GPU 活跃度只能走 `powermetrics`，但那个**必须 root**。

## 一个设计细节

收起态 42×96，展开态 288×96 —— **两种状态高度完全相同，只变宽度**。

这不是随意定的：如果展开时高度也变，鼠标可能落在展开后窗口的边界之外，立刻触发 `mouseExited` → 收起 → 又 `mouseEntered` → 展开，形成闪烁死循环。等高设计让鼠标始终在窗口内，规避了这个问题。

## 使用

```bash
./build.sh                       # 编译（只需 Command Line Tools，不需要完整 Xcode）
open PressureHUD.app             # 运行
./PressureHUD.app/Contents/MacOS/PressureHUD --selftest          # 打印一次采样
./PressureHUD.app/Contents/MacOS/PressureHUD --snapshot ./shots  # 离屏渲染预览图
./PressureHUD.app/Contents/MacOS/PressureHUD --uitest            # 无头测试展开/收起/吸边状态机
```

**退出**：右键 → 退出（或 `pkill -f PressureHUD.app`）。

设置存在 `NSUserDefaults`（`local.pressurehud`），想恢复默认：

```bash
defaults delete local.pressurehud
```

## 分发说明

读 `IOAccelerator` 意味着**不能沙盒化**，因此上不了 Mac App Store。给别人用需要 Developer ID 签名 + 公证（$99/年）。本地自用 `build.sh` 里的临时签名（`codesign -s -`）就够了。
