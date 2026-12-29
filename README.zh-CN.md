# Crucible

**Agent 原生的 ECU 烧录——CAN、DoIP 和 LIN 上的 UDS，由声明式烧录计划驱动，为编码 agent 而生。**
一个聚焦的烧录流程：面向 CI 与 agent 自动化的 AGPL 引擎、无常驻进程的 CLI、确定性 JSON、明确的退出码，以及让 agent 排查失败的证据。开发重点是真实 ECU/适配器验证，而非收费版本。

[![CI](https://github.com/turlamai-labs/crucible/actions/workflows/ci.yml/badge.svg)](https://github.com/turlamai-labs/crucible/actions/workflows/ci.yml) ![platform](https://img.shields.io/badge/platform-Windows_%7C_Linux_%7C_macOS-lightgrey) [![built with](https://img.shields.io/badge/built%20with-Racket-9F1D35)](https://racket-lang.org/) [![License](https://img.shields.io/badge/license-AGPL--3.0-blue)](LICENSE)

[English](README.md) · **中文** · [用户手册](https://crucible.jrtx.site/guide.html)

## 开始使用

AGPL 引擎、CLI 和 MCP 保持免费，包括在既有许可下的 CI 使用。经过验证的官方工程资产在规划中；目前不出售收费版本。桌面源码/预览路径面向 macOS、Windows 和 Linux。已发布的压缩包集合并不表示每个适配器、ECU 或总线都已通过验证。

[安装、首次使用、隐私、备份与恢复](docs/USER-GUIDE.zh-CN.md) · [English](docs/USER-GUIDE.md)

## 为什么做 Crucible？

今天的汽车烧录意味着 vFlash：昂贵的按席位授权、Windows GUI，以及只能通过 agent 无法驱动的 COM API 做自动化。烧录知识本身——seed-key 算法、内存布局、时序——曾经是长期积累出来的护城河。AI 时代这条创作成本坍塌了：agent 可以根据 OEM 规格书起草一份烧录计划。真正剩下的价值是**闭环**：生成计划 → 校验指纹 → 带电源/时序保护地烧录 → 失败时收集证据 → 重新生成。

Crucible 就是围绕这个闭环构建的。

- **声明式烧录计划** —— 每个 ECU 一份 JSON 文档：段（inline、BIN、Intel HEX、S-record）、会话、带可插拔 key provider 的 security access、erase/download/verify 流程、时序、恢复策略、电源保护、ECU 身份门、期望指纹。
- **ODX 导入 + 计划 lint** —— 把 ASAM ODX（`.odx`/`.pdx`）的烧录子集（MEMORY-SEGMENT 范围、inline DATA、DATAFILE 引用）导入为计划，并如实报告所有未转换的内容；在任何驱动调用之前，对计划做 lint，检查重叠段、空范围和间隙。
- **真实传输层** —— SocketCAN（Linux）、PEAK PCAN（Windows）、DoIP（以太网）。底层是经典 CAN **和 CAN FD** 上的 ISO-TP（ISO 15765-2）（计划 `dataLength` 最高 64、SocketCAN FD 组帧、模拟 FD 总线）。**LIN 上的 UDS 以仿真形式交付**（ISO 17987-3 风格的诊断组帧，`--transport lin`）：协议层完整且经 CI 测试；硬件 LIN 适配器是后续工作。**DoIP 已经硬件在环验证**：在分段下载架构的参考 ECU 上经普通以太网连续两次复现完整闭环（擦除到复位后身份门）——证据报告见 issue #4。
- **Agent 优先的 CLI 与 MCP 服务端** —— 确定性 JSON 输出、永不撒谎的退出码，以及失败证据（有界、带指纹、可审计），让 agent 无需人类打开厂商工具就能诊断并重试。同一引擎也通过 stdio 讲 MCP：`validate`、`flash`、`request`、`udid` 和 ODX 导入都是 agent 工具。
- **默认安全** —— 计划在任何驱动调用之前校验期望指纹；编程中的电源保护在电流越界时中止；破坏性操作会明说。

不是 CANoe 克隆：没有整车网络仿真、没有 CAPL、没有分析窗口合集。只把一个闭环诚实地做完。

## 状态

**v0.2.0 —— 刷写驾驶舱**：v0.1.x 的全部底座（带 P2/P2\* 和 NRC 处理的 UDS 引擎、每步留审计的烧录工作流、声明式计划、指纹门、DTC 读取/清除、Intel HEX + S-record + BIN 模型、可插拔安全 provider、模拟 CAN 与 DoIP 上的 ISO-TP、内置模拟 ECU）之上补齐 vFlash 级能力面：ECU 身份门、刷写报告、轮询式擦除、通用例程步骤、复位后确认门、强制执行的 `onFail` 恢复、带可插拔电表 provider 且强制执行的 `powerGuard`、DoIP 有界重连，以及三个桌面宿主中的原生 Flash 按钮。

DoIP 已真机验证并交付（见支持矩阵）。下一道门：硬件 LIN 适配器与计划库。CAN FD 已交付：在计划里设置 `"dataLength": 64`（见 `examples/plan.sim-fd.json`），整个闭环——包括模拟 ECU——都会以 FD 组帧运行。LIN 以仿真形式交付：`racket app/cli.rkt flash examples/plan.sim.json --transport lin`。

**已发布**：v0.2.0 交付 agent 优先 CLI 与三个桌面宿主，覆盖 Windows x64、Linux x64/arm64 与 macOS arm64/x64——每平台一个带版本号的 ZIP，外加一份经校验的 SHA256SUMS，经 `dl.jrtx.site` 从[产品页](https://crucible.jrtx.site/)提供下载（[GitHub Releases](https://github.com/turlamai-labs/crucible/releases/latest)是回退入口，并承载发布说明）。双语用户手册：<https://crucible.jrtx.site/guide.html>。

## 快速开始

下载已发布的 CLI（无需 Racket），解包后对内置模拟 ECU 烧录——无需硬件：

```bash
unzip crucible-0.1.0-macos-arm64.zip -d crucible
./crucible/bin/crucible flash examples/plan.sim.json
```

或从源码运行：

```bash
git clone https://github.com/turlamai-labs/crucible.git
cd crucible
raco pkg install --auto --name crucible --link racket
racket app/cli.rkt flash examples/plan.sim.json
racket app/cli.rkt validate examples/plan.sim.json
racket scripts/mcp-smoke.rkt   # agent 接口：stdio 上的 MCP
```

把 OEM 的 ODX/PDX 导入为可编辑的计划（支持的子集会如实报告——所有未转换的内容都落在 `issues` 里）：

```bash
racket app/cli.rkt odx-import oem-flash.pdx > plan.json
racket app/cli.rkt validate plan.json
```

编码 agent 可以通过 MCP（`racket app/mcp.rkt`）校验并仿真整个闭环：`crucible_validate`、`crucible_flash`、`crucible_request`、`crucible_udid`、`crucible_odx_import`。

在实现绑定目标的授权之前，MCP 刷写仅限仿真器。真实 DoIP 请求仅限 ReadDataByIdentifier（0x22）；真实刷写请使用工程师操作的 CLI。未知传输类型会被拒绝，不会回退到仿真。

默认传输是内置模拟 ECU——整个烧录闭环无需硬件即可运行（真实输出）：

```json
{"bytes":30,"error":null,"fingerprint":"144252e810505c9f","ok":true,"steps":["diagnostic-session","security-access","erase","download","verify","ecu-reset"]}
```

经 DoIP 对真实 ECU 烧录：

```bash
racket app/cli.rkt flash plan.doip.json --transport doip --host 192.168.0.1
```

## CLI

| 命令 | 用途 |
|---|---|
| `flash <plan.json>` | 运行一份声明式烧录计划（指纹门、电源保护、恢复） |
| `verify <plan.json>` | 只做计划 + 指纹检查——不接触 ECU |
| `dtc read \| clear` | 诊断故障码（UDS 0x19 / 0x14） |
| `request <hex>` | 发送一条原始 UDS 请求 |
| `udid <did>` | 读取一个 DID（22 XX XX） |
| `--version`（亦可用 `-v`、`version`） | 以一行 JSON 输出版本身份（`ok`、`product`、`version`）——不接触传输层，退出码 0 |

退出码：`0` 成功 · `1` 烧录/断言失败 · `2` 用法错误 · `3` 未找到 · `4` 传输层错误。

每条命令输出一个 JSON 对象——camelCase 字段、稳定的名称、有界的错误文本——agent 无需抓屏即可解析输出。

`flash <plan> --report <path>` 额外把本次运行写成一个 `crucible.report/v1` 证据文件：UTC 起始时间、传输层、带耗时的审计步骤、身份与指纹门记录、结果。失败的运行同样会写出报告——失败才是最重要的证据。

`--transport doip --reconnect N [--reconnect-delay-ms MS]` 在连接断开时重试（ECU 复位会让链路断开，并在其启动窗口内持续不可达）——有界次数，每轮重新建立连接 + routing activation；UDS 失败永远不会由这一层重试。

## 烧录计划

```json
{
  "segments": [{ "address": "0x08000000", "file": "app.hex" }],
  "securityLevel": 1,
  "keyDeriver": "xor0x5a",
  "onFail": "resetAndRetry",
  "powerGuard": { "minMa": 5, "maxMa": 1500, "pollMs": 200, "provider": { "kind": "sim", "ma": 1500 } },
  "expectedIdentity": [{ "did": "0xFD00", "value": "ready" }],
  "expectedFingerprint": "e3400821709d3e50"
}
```

- `onFail` —— `retry` 或 `resetAndRetry`：仅在初始建立会话时收到明确的 NRC 0x21 才重启一次；后者要求复位已被确认。安全访问或编程开始后不会自动重放事务。
- `powerGuard` —— 强制执行：在 erase/download 期间轮询配置的电表 provider（内置 `sim`，或输出实时 mA 的外部 `command:` 脚本）；电流越界即永久中止——安全事件永不重试。
- `expectedIdentity` —— ECU 身份门：作为烧录的第一步读取 DID 并逐字节比对；目标不对就绝不触碰。
- `erasePoll` —— 面向分片擦除 ECU 的轮询式擦除：重复调用擦除例程直到状态字节报告完成（`statusByte`/`maxRounds`/`roundTimeoutMs`），耗尽后如实中止。
- `routineSteps` —— 在固定序列点调用厂商例程（`before-erase`、`after-verify`）：预检与激活作为声明式计划条目，要求正响应，原始字节进入审计。
- `postResetGate` —— EcuReset 之后轮询一个 DID 直到字节匹配；ECU 必须证明自己健康回来，运行才报告成功。
- `expectedFingerprint` —— 锁定镜像；不匹配会在任何驱动调用之前被拒绝。

段可以使用 inline hex（`data`）或原始 `.bin` 文件（`file`），相对计划所在目录解析。Intel HEX / S-record 解析随镜像模型交付；`.hex`/`.s19` 文件的计划级接线即将推出。内置之外的 seed-key 算法以外部命令接入：`"keyDeriver": "command:./my-oem-algo"`。

完整字段参考与可直接复制的示例见[用户手册](https://crucible.jrtx.site/guide.html)。

## 测试

内置模拟 ECU 让真实的 ISO-TP/UDS 协议栈无需硬件即可应答：

```bash
raco test racket/crucible
```

## 许可

AGPL-3.0。

### 从源码运行 MCP

运行 `app/mcp.rkt` 或 `scripts/mcp-smoke.rkt` 之前，先安装公共传输库。独立 CLI 压缩包不包含 MCP 服务端。客户端必须先发送完整的 MCP initialize 请求，再发送 `notifications/initialized`，之后才能列举或调用工具。

```sh
raco pkg install --auto --no-docs --name mcp-stdio 'https://github.com/turlamai-labs/mcp-stdio.git#daa11419a56ca9f8a49c6b1673306c0fe9301fdd'
```
