# Bouncer agent guide

Use `project.yml` as the only Xcode source of truth and regenerate with
`mise exec -- xcodegen generate`. Keep domain/persistence and generated API types
in `Sources/Shared`, Mac-only socket/TOML code in `Sources/Core`, and platform UI
in `Sources/App` or `Sources/Mobile`.

`API/openapi.yaml` is the public operation contract. Run `scripts/generate-api.sh`
after changing it, implement the required Swift service method, and add meaningful
GUI/CLI/HTTP verification. Custom behavior belongs in `Sources/CLI/Custom` Swift.
Never edit generated files or add a parallel handwritten route/command catalog.
Read [Keeping the UI, CLI, and HTTP API consistent](docs/interface-consistency.md)
when adding capabilities or changing UI/service boundaries. Apply its generic
feature-authoring loop to this app's domain.

The automation runtime, CLI support, and generator come from the shared package
`../Packages/AppAutomation` (referenced from `project.yml`); this folder keeps no
copy of it. `scripts/verify.sh` and `scripts/generate-api.sh` are wrappers around
`../tools/automation/`, and `scripts/verify-no-coverage.sh` and
`scripts/publish-release.sh` around `../tools/`. Fix behavior in the shared code,
never in a wrapper, and never reach outside those two folders. The contract uses
the compact form: an operation declares its body fields in `x-body` and its result
in `x-result`, and every input needs a `description`, which is its `--help` text
(generation fails without one). Bouncer's own compiler-boundary probes, if it
gains any, go in `scripts/compiler-boundary-probes.py`.

The app owns mutable domain data. Both transports use the same service; the CLI
never opens a second mutable store. Commands are non-interactive, accept `--json`,
print results to stdout and errors to stderr, and require `--force` for destructive
actions. Use the shared TOML store for all non-secret runtime settings; no
`UserDefaults` or `@AppStorage`. There is no HTTP server.

Bouncer-specific: blocking is done by a Network Extension packet tunnel
(`Sources/Tunnel`) that claims only the virtual resolver 198.18.0.1 and becomes the
system DNS server; this takes priority over iCloud Private Relay. Invariant: blocks
must never outlive the app — quitting stops the tunnel, and the tunnel stops itself
when the app's heartbeat (every 0.5 s) lapses for `TunnelConstants.heartbeatTimeout`.
Keep that true for any change. `Sources/Filter` is compiled into both Core and the
tunnel; keep it Foundation-only. The tunnel needs development signing with a
provisioning profile: install with `scripts/try-dev.sh`, not ad-hoc try-it builds.
Use `InMemoryFilterBackend` in tests; the first `bouncer on` on a machine shows a
macOS VPN-approval prompt, so don't run it without the user.

Run `scripts/verify.sh` before handoff; CI executes the same deterministic gate.
It prints one `VERIFY <step> PASS|FAIL` line per step and must end with
`VERIFY RESULT PASS`; `--only a,b` and `--from step` run part of it while iterating.
UI persistence writes must use generated operations via Swift services. Add a
meaningful Swift scenario with every operation; exact declared coverage and all
three execution paths are enforced by the test runner. Use `*ReadAccess` protocols
for public read surfaces; keep underlying mutation methods internal to Core and
extend compiler probes for new stores. Test native action delegation and read-model
refresh after CLI/API mutations. Presentation state can stay local to views.

Verify the bundled CLI and tunnel extension, graceful shutdown, and no coverage instrumentation before
installation or release. CloudKit checks require real provisioning and the same
long-lived container on both platforms. Report unavailable CI enforcement or device
verification explicitly; the gate uses compiler results and assertions, with no
LLM pass/fail step.

DNS blocking can't cut connections that already exist, so a "site still loads" report may just be a browser
reusing an open connection. macOS runs one VPN at a time, so another installed VPN client conflicts with the tunnel.
