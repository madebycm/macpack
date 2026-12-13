# Changelog

## Unreleased

- Failed installs show the package's own reason (its pre/postinstall script output from `install.log`) instead of Installer's generic "Contact the software manufacturer".
- Packages that refuse to install while audio hosts run (e.g. Pianoteq with Ableton Live open) wait as "Waiting for apps", name the blocking apps, and install automatically once they quit; idle AU hosting services left behind by a closed DAW are stopped and the install retried once.
- "Use Installer" manual fallback on failed or waiting rows opens the package in Apple's Installer without MacPack re-intercepting it.
- Post-install cleanup runs each stage independently, names the failed stage with a traceback, and keeps a 40-run log history under `/Library/Logs/MacPack/history`; the fresh-install VST3 pass is labelled so it no longer reads as a duplicate.
- Melodyne is protected from duplicate-format and optional broken-signature cleanup, including fresh-install VST3 cleanup.
- Installer-service setup now registers missing embedded services, reports failed connections accurately, and reconnects waiting packages after setup, activation, or retry.
- Package reinstalls reload the on-demand helper so updates and repairs take effect immediately.
- Cleanup continues when Ableton's database is unreadable, preserving VST3s whose AU compatibility cannot be verified.
- Packages inside other apps' sandbox containers (auto-updater downloads such as Shottr's) are left to Installer.app instead of being intercepted into a staging copy macOS app-data protection denies.
- A freshly routed package whose staging still fails is handed back to Installer.app so the install proceeds normally, with a one-shot interception bypass that prevents a recapture loop.
- Code-controlled, manifest-driven post-install hook platform with a dedicated queue phase and persistent cleanup status.
- Exact canonical `vst` alias cleanup, including Ableton, FabFilter, Revoice Pro, Waves, and Max for Live special cases.
- Recoverable cleaned-plugin storage, root-helper execution without another password prompt, checksum fixtures, and focused regression tests.
- Package-BOM evidence for cleaning fresh exact AU/VST3 pairs before Ableton’s index catches up, while preserving every protected/prefer-VST3 exception.
- A substantially smaller, active-screen-bounded corner HUD and click-to-prioritize queue rows.

## 0.1.0 — 2026-08-21

- Hidden `.pkg`/`.mpkg` Finder interceptor with an immediate persistent queue.
- Multi-package capture with direct `libproc` inspection and a tested `lsof` fallback.
- Per-job staging for packages in macOS privacy-protected folders.
- Tiny nonactivating corner progress panel and full queue/preferences window.
- Signature-restricted privileged XPC installer with launch-on-demand lifecycle.
- One-time package installer, login startup, queue recovery, and retry.
- Reproducible app/package scripts, self-tests, CI verification, and notarization hook.
