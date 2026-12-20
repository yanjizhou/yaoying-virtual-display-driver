# Code Signing Policy

This project builds and distributes the open-source **Yaoying Virtual Display Driver** (Windows UMDF 2 / IddCx 1.4 Indirect Display Driver) with cryptographic code signing so users can verify binary authenticity and integrity.

## Code Signing

> **Free code signing provided by SignPath.io, certificate by SignPath Foundation**

Release binaries published on GitHub Releases are signed using a code-signing certificate issued to the **SignPath Foundation**:

- **Private Key Custody**: Signing keys are generated and stored exclusively inside Hardware Security Modules (HSM) managed by SignPath. Project maintainers never have access to the private key.
- **Expected Publisher**: Signed Windows artifacts display **SignPath Foundation** as the verified publisher.

## Signed Artifacts

The signing pipeline covers the following release files produced by public GitHub Actions workflows for `x64` and `ARM64`:

- `yaoying_idd.dll` (UMDF 2 / IddCx 1.4 Indirect Display Driver)
- `yaoying_idd.cat` (Driver package security catalog)

Unofficial builds, pull-request builds, local builds, and source archives are not signed under this policy.

## Build & Release Process

1. **Public CI Provenance**: Every release artifact is compiled exclusively on GitHub-hosted Windows runners (`windows-2022`) from tagged commits in this public repository using official Microsoft Windows SDK / WDK NuGet packages.
2. **Automated Submission**: GitHub Actions submits only the built release packages to SignPath.io via `signpath/github-action-submit-signing-request` with commit and build provenance verification.
3. **Explicit Approval**: Each release signing request requires manual inspection and approval by an authorized project approver prior to signing and publication.

## Team Roles

- **Committers & Reviewers**: Maintain source code, review pull requests, and ensure all builds remain reproducible and free of third-party closed-source binaries.
- **Approvers**: Authorized project maintainers who inspect CI build logs and approve SignPath signing requests.
- **Account Security**: All committers, reviewers, and approvers enforce Multi-Factor Authentication (MFA) on both GitHub and SignPath accounts.

## Privacy Policy

- **Zero Telemetry / Offline Driver**: `yaoying_idd` is a purely local Windows user-mode display driver (`WUDFHost.exe` / `IddCx`). It makes **no network connections**, collects **no personal data**, and sends **no telemetry** to any remote server.
- **Build Metadata**: During automated CI signing, standard build metadata (repository URL, Git commit SHA, workflow run ID, and artifact hashes) is transmitted to `SignPath.io`. See the [SignPath Privacy Policy](https://signpath.io/privacy-policy) for details.

## Reporting Security or Signature Issues

If you discover a security vulnerability, unexpected antivirus alert, or signature verification mismatch on an official release asset, please follow [SECURITY.md](SECURITY.md) or open an issue on GitHub.
