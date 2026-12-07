# Changelog

## [1.0.1] - 2026-12-07

- Return structured cleanup results only to Intune; preserve full local console logs.
- Add optional headless JSON results transport and explicit missing-results reporting.
- Align engine and wrapper release versions and separate wrapper log names.
- Retain cleanup defaults, simulation and normal CLI/GUI behaviour.


## [1.0.0] - First formal release

- Endpoint Cleaner GUI and headless cleanup engine promoted from 0.4.0.
- Intune wrapper supports explicitly selected cleanup tasks, simulation, age filtering, logging and bounded Intune output.
- Documented detection-only one-time and recurring deployment, and optional conditional detection/remediation pairs.
- All wrapper cleanup switches remain disabled by default; simulation remains enabled.
- Release preparation updates the engine version, wrapper header and download URL to the matching v1.0.0 tag, and separates wrapper and engine log names.

### Deployment notes

Publish the release tag before using the matching wrapper. Use a reviewed commit SHA or controlled internal hosting for stronger supply-chain controls. Pilot test under Windows PowerShell 5.1 and SYSTEM before live deployment. Higher-impact tasks require explicit approval. This release does not imply Microsoft certification or completed production validation.
