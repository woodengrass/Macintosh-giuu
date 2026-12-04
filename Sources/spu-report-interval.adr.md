# 啟用 SPU 加速度計時明確設定回報間隔

Date: 2026-12-04
Source: agent

## Need
HID 裝置開啟後能即時收到加速度資料。

## Tried
- MacBook Air（M2、macOS 26.7.1）：只設定供電和啟用回報，兩項都回傳成功，但 App 逾時且驅動事件數為零。

## Decision
啟用回報時也寫入 `ReportInterval`（1,000 微秒）。同一台 Mac 的實測開始收到資料，靜置時約 1 g。

## Revisit when
支援的機型或 macOS 版本不再接受此設定，或改用其他感測器介面。
