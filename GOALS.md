# Macintosh-giuu

## Goals
- 兩台 Mac 之間用一個實體手勢（例如頭碰頭、朝對方甩一下）觸發，互相偵測並傳送檔案或聯絡方式；手勢不限於碰撞。

## Non-goals
- 目前不支援 iPhone／iOS。

## Constraints
- Swift 原生。
- 不一定要上 Mac App Store，可用 Developer ID 自行發佈（因此可用未公開的 IOKit 感測器）。
- 可以使用麥克風與加速度感測器。
