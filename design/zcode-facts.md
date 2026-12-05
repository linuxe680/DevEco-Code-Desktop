# ZCode 事实核查

## 核查时间

2026-12-05。

## 官方来源

- 仓库：`https://github.com/zai-org/ZCode`
- 仓库标题：Z.ai's coding agent harness. Powerful, intelligent, extensible.
- 许可证：Apache-2.0（`LICENSE` 与 `package.json` 一致）。
- 当前远端 `main` HEAD：`a4b4445141eb7d3b3e99eada9292775383bfc44e`
- 本机安装版：`/Applications/ZCode.app`，版本 `4.1.2`，build `4.1.2.11125`，bundle id `dev.zcode.app`。

## 技术栈

- 桌面端：Electron，Info.plist 中 `NSPrincipalClass` 为 `AtomApplication`，并含 `ElectronAsarIntegrity`。
- 前端：React 19.2.7（pnpm override），TypeScript 6，Vite，Tailwind 相关依赖。
- Monorepo：pnpm workspace，要求 Node `>=24.0.0`、pnpm `10.33.2`。
- 主要 workspace：`packages/ui`、`packages/web`、`packages/desktop`、`apps/zcode-cli`、`packages/design-runtime` 等。
- 本机安装资源包含 `Resources/app.asar` 与 `THIRD-PARTY-NOTICES.md`。

## 复用结论

- 可以合法研究源码和借鉴设计思路；Apache-2.0 允许派生作品，但引用代码/资源时必须保留版权、许可证与变更声明。
- 不能把 ZCode 的 Electron/React UI 直接放进当前 SwiftUI 应用；技术栈完全不同，强行嵌入会引入巨大依赖与维护风险。
- 不从 `app.asar` 提取 UI 代码、logo、字体或第三方素材；只用可见界面截图做视觉参考。
- 可借鉴：侧栏信息层级、工作台密度、工具栏节奏、状态表达、空态引导、工具/权限卡的语义分组。
- 不复用：React 组件、asar 资源、商标图形、字体文件、第三方库代码。

## 目标项目适配边界

- 当前项目是 SwiftUI + SwiftPM，目标 macOS 12+。
- 所有设计实现必须落在现有 SwiftUI 视图与 `Theme.swift` token 上。
- 不改变服务端协议、SSE 事件、会话隔离、导出格式和现有快捷键。
