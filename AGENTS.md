# AGENTS.md

## 长期产品契约（2026-12-05，必读）

每轮开发必须先阅读 [PRODUCT-CHARTER.md](PRODUCT-CHARTER.md)：Ethernet First / Transport Agnostic / Hardware Agnostic / Agent Native / Flashing First。按其范围、优先级、执行安全和 PR 评审规则选择及验收任务；不得擅自扩张为 CANoe、开发自有硬件或启动收费业务。Bootloader/OTA 仅保留长期技术协同方向。功能成熟前禁止讨论、设计或实施商业模式、定价、收费、付费版本、商业授权、支付、订阅、试用或付费门禁，不为其预留架构或开发任务；成熟后须由所有者另行提出才重新评估。真实 ECU 的安全授权、源码许可与发布验签不受影响。改变长期原则须所有者明确批准并版本化记录。现行家族质量优先政策与具体设计/交付门禁继续有效。

## 家族设计（必读入口）

- 设计/UI 任务先加载 `tlai-product`，必读 `references/policy.md` 与 `references/design-standard.md`（理念、决策规则、UI 验收）。技能缺失时读取 ZCode 真源：macOS/Linux `~/Sync/ZCode/skills/tlai-product/`；Windows `D:/ZCode/skills/tlai-product/`。无法读取须报告规范未核验，不凭记忆跳过。
- 家族规范管共性；本仓现有设计、行为与 token 真源管具体值和产品差异。例外记回原契约，不复制家族规则或新增数值表；已有界面按下一次相关切片渐进对齐。
- 改界面先改原型、落账后实现；按家族 UI 清单与本仓当前技术线的既有门禁验收，原型对照和真实交互证据都要保留；对外宣传使用验收后的实物截图。

## 实现路由（agent 按任务读真源）

- 实现界面以 `design/prototype/` 为准：对照 HTML/CSS/JS 与实物截图验收，不依赖散文复述。
- Token/几何值真源 = `design/prototype/shared.css`（亮暗成对；无 shared.css 的仓 = design/prototype/ 各页样式）；`design/DESIGN.md` 只记语义名、用途与决策。
- 行为边界与跨平台一致性以 `design/DESIGN.md` 的不变式与平台差异节为准。
- 改界面先改原型再改实现（tlai-product）；动共享层（design/、shared/）先 issue 声明，同 commit 落契约。

## Current owner decision — 2026-11-18 quality-first

This is a **non-commercial development product**. The previous 2026-10 authorization, pricing, trial, Pro and Permit/Commerce rollout decisions are canceled. Do not implement or restore checkout, activation, subscription, paid feature gates, trial expiry or update-entitlement windows. Keep source licenses, release-signature verification, privacy protections and tested data migration intact. Focus only on real product functionality, native platform parity, recovery, clear bilingual READMEs and honest website status. Read the [current family policy](https://github.com/turlamai-labs/turlamai.github.io/blob/master/PORTFOLIO.md) before every development slice.

Crucible——agent 原生的 ECU 烧录工具（UDS over CAN/DoIP/LIN，声明式 flash plan，确定性 JSON 与退出码），Racket 独立引擎 + Glaze 唯一目标桌面宿主 + 独立 CLI/MCP；发行验签通过 Waybill 与 Keel。旧宿主仅在迁移验收期间保留，禁止新增旧框架功能。

## 结构

- `racket/` — Racket 引擎（`racket/crucible` collection，flash 核心/plan 模型）
- `app/` — 独立业务核心 `domain.rkt`、CLI、MCP、CLI 更新签名策略；`backend.rkt` 为待删除的旧适配层
- `host/` — Glaze 桌面入口、Web 资源、真实窗口与打包仿真验收
- `macos-host/`、`windows/`、`linux/` — Rivet 三宿主腿（对应平台机器独占开发，验证跨腿走 CI）
- `site/` + `docs/` — 产品站（GitHub Pages）与用户手册
- `examples/` — flash plan 示例；`assets/`、`dist/`、`packaging` 产物相关

## 常用命令

```bash
# 引擎与入口（CI 同款）
raco pkg install --auto --name crucible --link racket
raco pkg install --auto --no-docs 'https://github.com/turlamai-labs/rivet.git#b9811930fcda0893cf5de40a41f4a25d539b958e'
raco make app/backend.rkt
raco make app/cli.rkt
raco test racket/crucible
raco rivet acceptance
```

## 验证与发版

- CI（`ci.yml`）：多平台 matrix 装 rivet pin → raco make 入口 → raco test 引擎。
- 产品验收（`acceptance.yml`）：三平台构建并打包原生 GUI，以系统无障碍接口点击“Validate bench”，验证 RVT1、模拟 ECU 与原生结果展示的完整链路。
- 站点（`pages.yml`）：`docs/guide.html` 拷入 `site/` 后部署 GitHub Pages。
- 发版（`release.yml`）：tag `v*` 触发多平台产物构建；CHANGELOG 按 Keep a Changelog 格式随发版更新。发版前产物必须本机实测（家族教训）。

## 仓库特定规矩

- Glaze 固定消费 `47bd2f09f5e21a1e9cfb34572f4d897f5a142944`（0.20.0），Waybill 固定消费 `9aee43188f6a6e3e2178e728d69cbf51aeb0dad4`。禁止漂移到 main；升级 pin 同步 CI、验收与发行。旧宿主 pin 只允许迁移验收使用，验收完成即删除。
- 不得以 Racket/CLI 测试替代 GUI 交付证明。`racket scripts/glaze-package-smoke.rkt` 从临时应用源码副本构建实际 Glaze 分发包，删除该副本并移动分发目录后，在独立空目录启动并验证 12 项仿真/API 与原生窗口证据。该 smoke 不等于完整用户交互、安装/更新或 HIL 验收；完整替代前保留既有验收门禁。
- 站点 `site/` 为生成+手维护混合，改 guide 先改 `docs/` 再按 pages.yml 流程同步。

## 组合定位（Portfolio placement）

本产品目前是 **2026-11-18 质量与交付优先的非收费开发项目**。不重新引入旧版价格、购买、试用、Pro 或 Permit/Commerce 门禁；保持现行源码许可与更新签名安全。当前权威为 [产品组合策略](https://github.com/turlamai-labs/turlamai.github.io/blob/master/PORTFOLIO.zh-CN.md)，不是已经删除的产品定价文件。

## 产品交付与下一步（2026-11-18）

先完成真实主流程、错误与恢复、原生平台体验、更新验签及完整中英文文档/产品主页验收。不要实施收费功能，不能用网页或单测代替发行包可用性证据。

## Documentation languages

Public default documentation is English; maintain complete Chinese user paths in `*.zh-CN.md`, with reciprocal links. Update both languages when prices, quotas, installation, recovery, privacy or supported platforms change. API/protocol identifiers and commands remain unchanged; do not maintain a second normative protocol or implementation. Follow the [family language policy](https://github.com/turlamai-labs/turlamai.github.io/blob/master/docs/DOCUMENTATION-LANGUAGES.md). Existing internal notes are not a claim that every document is bilingual.

## Public product documentation

The paired `docs/USER-GUIDE.md` / `docs/USER-GUIDE.zh-CN.md` own the public installation, first-use, data/recovery, privacy and availability path. Keep the homepage and both README entry points aligned with them when behavior changes. Detailed technical contracts and the current implementation queue retain their existing owners. Do not publish target prices, a purchase link or a ready/secure/platform claim before its release evidence exists.
