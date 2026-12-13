# Signed CLI update roadmap

FlashPilot is distributed as standalone ZIP archives for Windows,
macOS and Linux. The GUI debug cockpit is not a published desktop
application. **Updates remain manual for installed CLIs**. The candidate
release workflow is configured to publish an Ed25519-signed feed
(`update-manifest.json`), but actual publication and installed-client
qualification remain outstanding. Existing published CLI versions do not
embed the official trust root. The source adds explicit local-manifest
commands; no automatic checks or installations.

## Phase 1: offline trust policy

`app/update-policy.rkt` is a non-networked update *preview* using the existing schema 1 payload with Waybill's framework-neutral signed envelope and selection primitives. The CLI component discriminator and wire format remain unchanged. It does not touch a device, replace the CLI,
read local flashing plans, or alter any configured transport. It requires:

- An explicit user or agent command before checking for updates.
- The **installed CLI's embedded** Ed25519 public key and pinned key ID.
  These may not be taken from the downloaded manifest, environment or a
  caller-controlled URL.
- A valid stable-channel, newer SemVer release for application
  `site.jrtx.flashpilot` and exactly the current OS/architecture.
- A `cli`-component portable ZIP entry with an immutable canonical tag URL:
  `https://github.com/turlamai/flashpilot/releases/download/v<version>/flashpilot-<version>-<os>-<arch>.zip`.
  Moving `latest` aliases are for human convenience, **not signed payload
  identity**.
- A 1 MiB maximum manifest and 512 MiB signed ZIP size limit. The
  downloader must also enforce the exact authenticated size and SHA-256.

Negative tests include forged signatures, wrong key ID, foreign-owner URLs,
query/fragment substitution, app-component substitution, unsupported platform,
downgrades and oversized metadata or payloads. CI runs these tests on all
three operating systems without accessing any production release credentials.

## Offline five-platform signing preparation

`scripts/sign-cli-update-manifest.rkt` prepares the exact signed vNext
manifest from these five versioned ZIPs: Windows x64; Linux x64 and arm64;
macOS x64 and arm64. Its required inputs are the version, build number,
physical archive directory, protected Ed25519 private key file, separately
pinned **client-trusted** public key file, and key identifier.

```sh
racket scripts/sign-cli-update-manifest.rkt \
  --version 0.2.0 --build 2 --dir dist \
  --private-key /secure/update-private.der \
  --public-key /secure/client-trust-root.der \
  --key-id flashpilot-release-2026
```

The script requires all five files, signs their exact SHA-256 and sizes with
the official immutable version-tag URLs, then verifies the written Ed25519
wrapper using the client public key *before atomically publishing* the
manifest. A signer mismatch or missing archive leaves an existing
manifest untouched. CI uses synthetic keys and disposable archives to test
this behavior on every platform.

**The candidate release workflow is configured to publish the signed feed**: the publish job
signs `update-manifest.json` with the `UPDATE_ED25519_PRIVATE_KEY_B64`
secret (base64 DER — the exact form `read-ed25519-private-key` consumes;
missing secret fails the release before anything is uploaded, so no
unsigned feed can ship) and attaches it as a release asset alongside the
archives. The release job requires an independently configured public trust root and checks that the private key matches it. The feed remains *not yet client-trusted* because installed clients do not embed that public root.

## Explicit archive download boundary

`app/cli-update-download.rkt` provides the framework-independent library boundary used by the candidate CLI commands. An explicit download action re-authenticates the original signed feed using a caller-supplied trusted key (production CLI must embed its independently authenticated root). It accepts only the eligible canonical CLI artifact, uses Waybill HTTPS transfer with signed length, SHA-256 and bounded time/size, checks the staged file again, and publishes its canonical versioned filename in an existing chosen directory without overwriting an existing path. Failed transfers remove staging; installation and executable replacement are out of scope. Offline tests inject a local synthetic byte stream; they do not claim live HTTPS or real extracted upgrade acceptance.

## Candidate CLI commands (not yet shipped)

```sh
flashpilot update check --manifest update-manifest.json
flashpilot update download --manifest update-manifest.json --output ./downloads
```

The operator obtains the signed manifest separately. Commands emit one JSON object; status 0 means a successful check or download (including no eligible update), 1 means rejected, unconfigured or cancelled, and 2 means invalid arguments. No runtime key or feed URL override is supported. The release build embeds only the independently configured public DER trust root; development builds with no embedded root fail closed before reading the file. Existing releases remain manual. The output directory must already exist; installation is separate. These commands require regression and release qualification before availability is advertised.

## Remaining release and CLI integration work

1. Provision a dedicated Ed25519 update signing key in the protected
   release system (`UPDATE_ED25519_PRIVATE_KEY_B64` — the publish job
   already fail-closes on it) and **embed only the authenticated public
   trust root** and key ID (`flashpilot-release-2026`) in built CLI
   distributions. Do not add private signing material to this
   repository.
2. Publish and qualify the feed: **workflow implemented, publication not yet verified** — the release job signs
   `update-manifest.json` as a release asset with fail-closed gate
   behavior and archive parity checks; once clients embed the trust root
   they can trust it with no feed-side change.
3. Qualify the candidate explicit `update check` and `update download` commands, including embedded trust-root tests and automatic feed discovery only on explicit request. No implicit update check on ordinary flash/validate/verify commands.
4. Keep installation a deliberate, separate operator action. If installed
   by a package manager, delegate to that manager. Never overwrite an
   in-use CLI executable or hide a failed replacement.
5. Exercise actual extracted-version N-to-N+1 upgrades on Windows, macOS
   and Linux, including user configuration preservation, cancellation and
   rollback, before advertising complete update support.

A signed manifest is necessary, but not sufficient to declare an actual
upgrade path working. Existing v0.1.0 builds will need a documented one-time
manual upgrade because they cannot trust a future feed retroactively.

Tracking issue: #17.
