# FlashPilot

**Agent-native ECU flashing — UDS over CAN, DoIP and LIN, driven by declarative flash plans and built for coding agents.**
A focused flashing workflow: an AGPL engine for CI and agent automation, a resident-free CLI, deterministic JSON, meaningful exit codes and failure evidence. Development focuses on real ECU/adapter validation, not a paid edition.

[![CI](https://github.com/turlamai/flashpilot/actions/workflows/ci.yml/badge.svg)](https://github.com/turlamai/flashpilot/actions/workflows/ci.yml) ![platform](https://img.shields.io/badge/platform-Windows_%7C_Linux_%7C_macOS-lightgrey) [![built with](https://img.shields.io/badge/built%20with-Racket-9F1D35)](https://racket-lang.org/) [![License](https://img.shields.io/badge/license-AGPL--3.0-blue)](LICENSE)

**English** · [中文](README.zh-CN.md) · [User guide](https://flashpilot.jrtx.site/guide.html)

## Start here

The AGPL engine, CLI and MCP remain free, including CI use under the existing licence. Validated official engineering assets are planned; no paid edition is on sale. The Glaze desktop preview now provides simulator readiness, bundled/local JSON plan selection, offline verification and a read-only verification-evidence view. Native file/save dialog qualification and the complete flashing journey remain in progress; desktop flashing is disabled. Real ECU programming remains an operator-controlled CLI task. The published archive set does not imply every adapter, ECU or bus has been qualified.

[Installation, first use, privacy, backup and recovery](docs/USER-GUIDE.md) · [简体中文](docs/USER-GUIDE.zh-CN.md)

## Why FlashPilot?

Automotive flashing today means vFlash: expensive per-seat licenses, a Windows GUI, and automation only through a COM API that agents can't drive. The flashing knowledge itself — seed-key algorithms, memory layouts, sequences — used to be a moat of accumulated authoring. In the AI era that authoring cost collapses: an agent can draft a flash plan from an OEM spec. What remains valuable is the **closed loop**: generate a plan → verify its fingerprint → flash with power/sequence guards → collect evidence on failure → regenerate.

FlashPilot is built around that loop.

- **Declarative flash plans** — one JSON document per ECU: segments (inline, BIN, Intel HEX, S-record), session, security access with pluggable key providers, erase/download/verify routines, timings, recovery strategy, power guard, ECU identification gate, expected fingerprint.
- **ODX import + plan lint** — import the flash subset of ASAM ODX (`.odx`/`.pdx`: MEMORY-SEGMENT ranges, inline DATA, DATAFILE references) into a plan with honest reporting of everything not converted; lint plans for overlapping segments, empty ranges and gaps before any driver call.
- **Real transports** — SocketCAN (Linux), PEAK PCAN (Windows), DoIP (Ethernet). ISO-TP (ISO 15765-2) underneath on classic CAN **and CAN FD** (plan `dataLength` up to 64, SocketCAN FD framing, simulated FD bus). **UDS over LIN ships simulated** (ISO 17987-3 style diagnostic framing, `--transport lin`): the protocol layer is complete and CI-tested; hardware LIN adapters are future work. **DoIP is hardware-in-loop verified**: the complete cycle (erase through post-reset identity gate) reproduced twice consecutively on a sectioned-download reference ECU over plain Ethernet — evidence report on issue #4.
- **Agent-first CLI and MCP server** — deterministic JSON output, exit codes that never lie, and failure evidence (bounded, fingerprinted, audited) so an agent can diagnose and retry without a human opening a vendor tool. The same engine also speaks MCP over stdio: `validate`, `flash`, `request`, `udid` and ODX import as agent tools.
- **Safety by default** — plans validate expected fingerprints before any driver call; in-programming power guards abort on out-of-band current; destructive plans say so.

Not a CANoe clone: no vehicle-network simulation, no CAPL, no analysis-window collection. One loop done honestly.

## Status

**v0.2.0 — the flashing cockpit**: everything v0.1.x shipped (UDS engine with P2/P2* and NRC handling, audited flash workflow, declarative plans, fingerprint gate, DTC read/clear, Intel HEX + S-record + BIN models, pluggable security providers, ISO-TP over simulated CAN and DoIP, built-in simulated ECU) plus the vFlash-class surface: an ECU identification gate, flash reports, polled erase, generic routine steps, a post-reset confirmation gate, enforced `onFail` recovery, enforced `powerGuard` with pluggable meter providers, bounded DoIP reconnect, and native flash buttons in all three desktop hosts.

DoIP shipped hardware-verified (see the support matrix). The next gates: hardware LIN adapters and a plan library. CAN FD shipped: set `"dataLength": 64` in a plan (see `examples/plan.sim-fd.json`) and the whole loop — simulated ECU included — runs FD framing. LIN shipped simulated: `racket app/cli.rkt flash examples/plan.sim.json --transport lin`.

**Released**: v0.2.0 ships the agent-first CLI and the three desktop hosts for Windows x64, Linux x64/arm64 and macOS arm64/x64 — versioned ZIP per platform plus one verified SHA256SUMS on the [Releases](https://github.com/turlamai/flashpilot/releases/latest) page. Bilingual user guide: <https://flashpilot.jrtx.site/guide.html>.

## Quick start

Download a released CLI (no Racket needed), unpack, and flash the built-in simulated ECU — hardware-free:

```bash
unzip flashpilot-0.2.0-macos-arm64.zip -d flashpilot
./flashpilot/bin/flashpilot flash examples/plan.sim.json
```

Or run from source:

```bash
git clone https://github.com/turlamai/flashpilot.git
cd flashpilot
raco pkg install --auto --name flashpilot --link racket
racket app/cli.rkt flash examples/plan.sim.json
racket app/cli.rkt validate examples/plan.sim.json
racket scripts/mcp-smoke.rkt   # agent surface: MCP over stdio
```

Import an OEM ODX/PDX into an editable plan (the supported subset is
reported honestly — anything not converted lands in `issues`):

```bash
racket app/cli.rkt odx-import oem-flash.pdx > plan.json
racket app/cli.rkt validate plan.json
```

Coding agents can validate and simulate the whole loop over MCP
(`racket app/mcp.rkt`): `flashpilot_validate`, `flashpilot_flash`,
`flashpilot_request`, `flashpilot_udid`, `flashpilot_odx_import`.

MCP flashing is simulator-only until target-bound authorization is implemented. Real DoIP requests are limited to ReadDataByIdentifier (0x22); use the operator CLI for real flashing. Unknown transports are rejected rather than falling back to simulation.

The default transport is a built-in simulated ECU — the whole flash loop runs hardware-free (real output):

```json
{"bytes":30,"error":null,"fingerprint":"144252e810505c9f","ok":true,"steps":["diagnostic-session","security-access","erase","download","verify","ecu-reset"]}
```

Against a real ECU over DoIP:

```bash
racket app/cli.rkt flash plan.doip.json --transport doip --host 192.168.0.1
```

## CLI

| command | purpose |
|---|---|
| `flash <plan.json>` | run a declarative flash plan (fingerprint gate, power guard, recovery) |
| `verify <plan.json>` | plan + fingerprint checks only — no ECU contact |
| `dtc read \| clear` | diagnostic trouble codes (UDS 0x19 / 0x14) |
| `request <hex>` | one raw UDS request |
| `udid <did>` | read a DID (22 XX XX) |
| `--version` (also `-v`, `version`) | version identity as one JSON line (`ok`, `product`, `version`) — no transport, exits 0 |

Exit codes: `0` ok · `1` flash/assert failed · `2` usage · `3` not found · `4` transport.

Every command prints one JSON object — camelCase fields, stable names, bounded error text — so an agent parses output without ever screen-scraping.

`flash <plan> --report <path>` additionally writes the run as a `flashpilot.report/v1` evidence artifact: UTC start, transport, the audited steps with timings, the identity and fingerprint gate records, the outcome. Failed runs write the same report — the failure is the evidence that matters most.

`--transport doip --reconnect N [--reconnect-delay-ms MS]` retries on connection drops (an ECU resetting takes its link down and stays unreachable through its boot window) — bounded attempts, fresh connect + routing activation each round; UDS failures are never retried by this layer.

## Flash plans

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

- `onFail` — `retry` or `resetAndRetry`: one restart only on explicit NRC 0x21 at initial session establishment; the latter requires a confirmed reset. No automatic transaction replay after security or programming begins.
- `powerGuard` — enforced: polls the configured meter provider (built-in `sim`, or an external `command:` script printing live mA) during erase/download; out-of-band current aborts permanently — safety events are never retried.
- `expectedIdentity` — ECU identification gate: DIDs are read and compared byte-exact as the first flash step; a wrong target is never touched.
- `erasePoll` — polled erase for slice-erase ECUs: repeat the erase routine until a status byte reports done (`statusByte`/`maxRounds`/`roundTimeoutMs`), abort honestly on exhaustion.
- `routineSteps` — vendor routine calls at fixed sequence points (`before-erase`, `after-verify`): prechecks and activations as declarative plan entries, positive response required, raw bytes audited.
- `postResetGate` — after EcuReset, poll a DID until its bytes match; the ECU must prove it came back healthy before the run reports success.
- `expectedFingerprint` — pins the image; mismatch is rejected before any driver call.

Segments take inline hex (`data`) or raw `.bin` files (`file`), resolved relative to the plan's directory. Intel HEX / S-record parsing ships in the image model; plan-level wiring for `.hex`/`.s19` files is coming. Seed-key algorithms beyond the built-ins plug in as external commands: `"keyDeriver": "command:./my-oem-algo"`.

Full field reference and copy-pasteable examples: the [user guide](https://flashpilot.jrtx.site/guide.html).

## Testing

A built-in simulated ECU answers the real ISO-TP/UDS stack hardware-free:

```bash
raco test racket/flashpilot
```

## License

AGPL-3.0.

### MCP from source

Install the shared transport before running `app/mcp.rkt` or `scripts/mcp-smoke.rkt`. The standalone CLI archives do not include the MCP server. Clients must send a complete MCP initialize request followed by `notifications/initialized` before listing or calling tools.

```sh
raco pkg install --auto --no-docs --name mcp-stdio 'https://github.com/turlamai/mcp-stdio.git#daa11419a56ca9f8a49c6b1673306c0fe9301fdd'
```
