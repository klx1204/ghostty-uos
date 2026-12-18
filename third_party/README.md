# Bundled runtime assistant libraries

These unmodified libraries are bundled privately under `/usr/lib/ghostty/lib`
(only loaded by Ghostty via its RUNPATH) so Ghostty can use Mesa's software EGL
vendor on UOS 20 systems whose system `libEGL`/`libgbm` symlinks are repointed
to the Mali GLES driver (EGL 1.4) by `/etc/dpkg/dpkg.cfg.d/01-relink-mali`.

| File | Source package | Version | License |
| --- | --- | --- | --- |
| `uos-libegl/libEGL.so.1` | `libegl1` (libglvnd, UOS 20) | 1.1.0.3-deepin1 | MIT |
| `uos-libgbm/libgbm.so.1` | `libgbm1` (Mesa, UOS 20) | 19.2.6.11-1 | MIT |

Both projects are MIT licensed (libglvnd, Mesa). The files are only used as a
fallback EGL dispatch/vendor bridge; the target system still provides the Mesa
EGL vendor driver (`libegl-mesa0`) and software DRI driver (`libgl1-mesa-dri`).
