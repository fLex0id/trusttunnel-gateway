# HYTR 0.2.1 — Original / Golden Baseline

Дата фиксации: 2026-12-08. Первый рабочий оригинал HYTR: владелец подтвердил успешную установку и работу на реальной паре VPS (Rocky Linux, x86_64). Это исходная точка дальнейшего развития, а не утверждение о длительном эксплуатационном тестировании.

## Точная идентификация

- Source commit: `337c45db3855b311c7c6470847c8e49a727b7251`
- Baseline branch: [hytr-baseline-0.2.1](https://github.com/fLex0id/trusttunnel-gateway/tree/hytr-baseline-0.2.1)
- Release / existing tag: [hytr-client-v1.3.0-r1](https://github.com/fLex0id/trusttunnel-gateway/releases/tag/hytr-client-v1.3.0-r1)
- [CI #11](https://github.com/fLex0id/trusttunnel-gateway/actions/runs/47919256946) — all jobs passed
- [Publication](https://github.com/fLex0id/trusttunnel-gateway/actions/runs/47921013102) — passed
- TrustTunnelClient: patched 1.3.0-r1. TrustTunnel Endpoint: 1.3.1 as installed in the verified deployment.
- Client x86_64 SHA256: `8a1c256d70264d64e6cc37b56db0a3fba21c197f5bc6cf4916da775c582001c7`
- Client aarch64 SHA256: `f420e49865be094bec3b8a1effa3c4f697d6512f8e73a9e6a9e8fcd44c5d8b33`
- CI candidate archive SHA256: `99c8904019eece1fa47eb0e2534adf72c3b7e48ecee5e94115a5c507964d8616` (CI artifacts expire; durable distribution is the existing GitHub Release).
- Installer and its checksum are stored in the release assets. The release tag points to the exact source commit above; generated installer assets must not be confused with any older checked-in generated installer.

## Change and release policy

1. Preserve the baseline branch, tag and release assets. Never force-push, retag, replace assets or reuse their names for a different build under the same release. The baseline is a known-good reference, not the development branch. GitHub branch/tag protections are recommended; this policy document does not itself enforce them.
2. Develop new versions separately on hytr-dev or feature branches. Use new version numbers and separate candidate assets. Do not modify the stable HYT/main distribution for HYTR experiments.
3. Reuse the exact verified component binaries, pinned by SHA256, when the upstream source revision, patch, toolchain, build flags, target and dependency inputs are unchanged. Never silently substitute a different build. A change to these inputs requires a new component build, new checksum and appropriate tests.
4. For menu/docs-only changes: syntax, affected UI/PTY tests and the relevant regression suite. For configuration/service changes: affected unit/integration tests, including the relevant preservation/rollback cases. For network/transport/firewall changes: full affected end-to-end integration, including recovery and fail-closed checks. Test the final assembled candidate separately before promoting it; retain direct and reverse mode regressions.
5. The next pipeline improvement should separate component compilation from installer generation and test jobs. Reuse release assets or a verified cache rather than rebuilding both architectures for every script change. Run the independent relevant tests in parallel; do not skip final release validation. This is a development policy, not a claim that the current workflow has already been accelerated.
6. Publish future candidates to unique versioned releases and verify them before user installation. Never let a development build overwrite the baseline. Production promotion and changes to real VPS are deliberate, separate actions.
7. Keep configuration backups locally on both VPS before upgrades; never publish credentials, pairing material, private keys or certificates containing private keys. The release is not a backup of deployed configuration. Do not treat a reinstall from the release as a complete restore of a live deployment; the installer can fetch other upstream components.
8. Preserve the original simple installation UX: versioned installer, separate checksum and automatic component verification. Keep experimental updates separate from the baseline. Until the update channel is explicitly checked, do not assume the existing self-update command is pinned to this release.

Future menu work must not change the working network behavior as a side effect. Avoid scope expansion until a concrete user request warrants it.
