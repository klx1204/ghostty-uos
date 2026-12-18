# ghostty-uos

GitHub Actions recipes to build a self-contained [Ghostty](https://ghostty.org)
`.deb` for **UOS 20 / Debian 10 (aarch64, glibc 2.28)**.

- The workflow runs on GitHub's native arm64 runner (`ubuntu-24.04-arm`).
- All compilation happens inside a `debian:buster` container so the produced
  binaries only require glibc 2.28 (UOS 20's glibc), while the newer
  GTK 4.18.6 / libadwaita 1.7.9 stack is built from source into a private
  prefix (`/usr/lib/ghostty`) bundled in the package.
- Upstream Ghostty is fetched read-only at pinned commit
  `415fd12c8c5161a2c0d08650a6e4b34f330e47f3`.

## Usage

1. Actions automatically run on push to `main`, or manually from the
   **Actions** tab via **Run workflow**.
2. Download the `ghostty-uos-arm64-deb` artifact (or on a machine with `gh`):

   ```sh
   gh run download -R klx1204/ghostty-uos -n ghostty-uos-arm64-deb
   ```

3. Install on the target UOS 20 arm64 machine:

   ```sh
   sudo dpkg -i ghostty_*_arm64.deb
   ```

The package installs `/usr/bin/ghostty` and its private runtime libraries under
`/usr/lib/ghostty/lib` (resolved via `RUNPATH`), so it does not replace the
system's GTK/GLib libraries.
