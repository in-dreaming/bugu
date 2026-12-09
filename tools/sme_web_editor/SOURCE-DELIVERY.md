# Bugu Web editor source delivery

This branch contains the editor and native authoring/build sources, with test
source and textual synthetic fixtures. It does not contain the original project
media, validation outputs, generated frontend, generated audio banks, recovery
history, or build caches.

From a fresh clone, initialize the pinned submodules with
`git submodule update --init --recursive`. The native tooling targets Zig 0.16.0.
The frontend targets Node.js 24.3 or newer.

```sh
cd tools/sme_web_editor
npm run build
npm test
```

The editor requires a local launch configuration and media you have permission
to use; see [Local workspace](local-workspace.md) and the
[authored timing contract](../../docs/design/sme-authored-timing-editor-v1-contract.md).
The authored native targets are `sme-authored-scene-project-v1-build`,
`sme-authored-scene-author-v1-build`, and `sme-authored-scene-author-v1-check`.
Use `zig build -l` to list the available targets.

Native package or media-based qualification that expects prebuilt banks,
recorded inputs, or private media is not part of this source-only verification.
Generate the relevant fixtures before running those scenarios.
