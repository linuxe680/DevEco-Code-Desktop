# 设计方向初稿

## 三个方向

- A · 精致 Codex 版：`01-refined-codex.html`
  - 最接近当前产品，风险最低。
  - 重点：字体层级、稳定间距、卡片边界、hover/active 反馈、状态表达。
  - 适合目标：不想大改信息结构，只把现有界面做精致。

- B · ZCode 工作台版：`02-zcode-workbench.html`
  - 借鉴 ZCode 的暗色工作台、信息密度、工具栏分组、状态胶囊。
  - 重点：更像专业 coding harness，侧栏分组更明确，主区更聚焦。
  - 适合目标：希望明显改变气质、向 ZCode/IDE 靠拢。

- C · 柔和高级桌面版：`03-soft-premium.html`
  - 暖纸色、中文衬线标题、低噪声卡片，更像精致桌面工具。
  - 重点：中文排版、留白、柔和层次、安静高级感。
  - 适合目标：希望和 Codex/ZCode 都拉开差异，形成自己的产品气质。

## 截图

- A：`design/screenshots/demos/01-refined-codex.png`
- B：`design/screenshots/demos/02-zcode-workbench.png`
- C：`design/screenshots/demos/03-soft-premium.png`

## 设计 lint 说明

三个初稿已用 `huashu-design` 的 `design_lint.py check` 跑过。它指出的问题集中在两类：

1. 桌面上刻意保留的 11–12px 元信息低于它的通用网页字号下限。
2. ZCode 方向使用暗色工作台，部分次级文字对比度未达到通用网页标准。

这些不是渲染错误；Playwright 渲染无 JS 报错。最终 SwiftUI 实装时会提高次级文字对比度、收敛过小字号，但不会把桌面端所有 meta 文本机械放大到网页标准。
