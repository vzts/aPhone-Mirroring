# CLAUDE.md

## Build

The generated `aPhoneMirroring.xcodeproj` is ignored. Edit `project.yml` and
regenerate the project. Use Xcode 26 or later, the macOS 26 SDK, XcodeGen
and Python 3. The deployment target is macOS 15.

```bash
./scripts/bootstrap.sh
./scripts/check.sh
```

The local check regenerates the project, runs package and hostless integration
tests, builds Debug and validates resources. For a focused package run use
`swift test --package-path Packages/<Name>`. See [Building](docs/BUILDING.md)
for ad-hoc signing, Android helper verification and optional live checks.

## Release

Releases are built locally and published with `gh`; there is no CI workflow.

1. Bump `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `project.yml`,
   add a `## [vX.Y.Z]` entry to `CHANGELOG.md`, commit `chore: release X.Y.Z`,
   and push `main`.
2. Run `./scripts/check.sh --release`. It checks both architectures, the
   absence of debug-only screens, bundled resources and the ad-hoc signature.
   The resulting app is `build/rel/Build/Products/Release/aPhone Mirroring.app`.
3. Put the app and an `Applications` symlink in a folder and run
   `hdiutil create -volname "aPhone Mirroring X.Y.Z" -srcfolder <folder> -format UDZO aPhone-Mirroring-X.Y.Z.dmg`.
4. `git tag -a vX.Y.Z -m "aPhone Mirroring X.Y.Z" && git push origin vX.Y.Z`, then
   `gh release create vX.Y.Z aPhone-Mirroring-X.Y.Z.dmg --title "aPhone Mirroring X.Y.Z" --notes-file notes.md --verify-tag`.
   The notes carry the CHANGELOG entry, the install steps (the app isn't
   notarized: System Settings › Privacy & Security › Open Anyway), and the
   DMG's SHA-256.
