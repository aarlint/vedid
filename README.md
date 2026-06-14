# vedid

Virtual EDID override for Apple Silicon macOS — a tiny CLI that changes what a
display reports about itself (resolution capabilities, **physical size / aspect
ratio**) without ever writing the monitor's hardware EEPROM.

It uses the private `IOAVServiceSetVirtualEDIDMode` SPI — the same RAM-only
mechanism BetterDisplay's "Apply Custom EDID" uses. The override lives in memory
and is reverted by `vedid reset`, unplugging the display, or a reboot. **It never
touches I2C/DDC EEPROM, so it cannot brick a monitor.**

## Why this exists

Some panels report a **physical size whose aspect ratio doesn't match their pixel
resolution**. The motivating case: a Samsung Odyssey G95NC (57″, native 7680×2160,
32:9) driven in Picture-by-Picture as a **3840×2160 (16:9) pane**. Its EDID still
declares the *physical* panel as 32:9 (1393×400 mm), so `CGDisplayScreenSize`
returns a 3.48:1 aspect while the pixels are 1.78:1.

League of Legends on Apple Silicon (running via Rosetta) builds its **3D camera
aspect from `CGDisplayScreenSize`**, not the pixel resolution — so the world
(towers, lanes, champions) renders **squished to ~0.51× horizontally** while the
2D HUD (which uses pixels) looks fine. No in-game resolution / window-mode /
aspect setting fixes it, because none of them change the *reported physical size*.

`vedid aspect` rewrites the reported physical size to match the pixel aspect. The
squish disappears.

```
$ vedid list
ID    NAME              VEND:PROD  PIXELS(AR)      PHYS mm(AR)     NOTE
3     Odyssey G95NC     4c2d:73d3  3840x2160(1.78) 1393x400(3.48)  ASPECT MISMATCH -> squish risk
1     Built-in          0610:a04e  3024x1964(1.54) 301x196(1.54)   builtin

$ vedid aspect                 # auto-matches the pixel aspect (16:9 here)
applied aspect 1.778; physMM now 712x400 (AR 1.778)

$ vedid install-agent --ratio 16:9    # survive sleep / replug / login
```

## Install

```sh
make
sudo make install            # -> /usr/local/bin/vedid   (or: make install PREFIX=$HOME/.local)
```

Requires Xcode command line tools. Builds a native arm64 binary (it refuses to
run under Rosetta). No entitlements, no root needed for the override itself.

## Usage

```
vedid list
vedid menu                                     menu-bar app (icon + per-display fix/reset, start-at-login)
vedid aspect  [--display SEL] [--ratio W:H]   patch reported physical aspect (default: match pixels)
vedid apply   [--display SEL] --edid FILE      apply a raw EDID file (128/256 bytes)
vedid dump    [--display SEL] [--out FILE]     print/save the current EDID (base64 to stdout)
vedid reset   [--display SEL]                  restore the factory EDID
vedid watch   [--display SEL] [--ratio W:H] [--edid FILE]   daemon: re-apply on reconnect/wake
vedid install-agent   [--display SEL] [--ratio W:H]         persist via a per-user LaunchAgent
vedid uninstall-agent
```

`SEL` = displayID number · `VENDOR:PRODUCT` in hex (e.g. `4c2d:73d3`) · a
substring of the display name · or `external` (the default — the first non-builtin
display).

### Menu-bar app

`vedid menu` runs a lightweight menu-bar app (no Dock icon). The menu lists every
external display with its status (`aspect ok` / `MISMATCH (squished)`); click one
to toggle the fix on/off. Managed displays are remembered and re-applied on
reconnect/wake/mode-change. A **Start at login** item installs a per-user
LaunchAgent (`dev.arlint.vedid.menu`) so the app launches itself at login.

### Persistence

The override is RAM-only and is dropped on reboot, display sleep that drops the
link, input/KVM switch, and unplug. `vedid install-agent` writes a per-user
LaunchAgent (`~/Library/LaunchAgents/dev.arlint.vedid.plist`, `Aqua`-session only)
that runs `vedid watch` and re-applies on every `kCGDisplayAddFlag` (with a settle
delay, because the framebuffer isn't ready the instant a display reconnects).

`vedid uninstall-agent` unloads and removes it.

## Safety

- **No EEPROM writes.** The destructive `IOAVServiceWriteI2C` path is not declared
  or referenced anywhere in the binary — it is structurally impossible for `vedid`
  to modify the monitor's hardware EDID.
- EDIDs are validated (length 128/256, magic header, per-block checksum) before
  being applied.
- The built-in display is never touched.
- `vedid` never writes to `/Library/Displays/...` overrides; it stays purely on the
  runtime path, so a reboot always reverts.

## How it works

| Step | Call |
|------|------|
| Find the display's AV service | walk `kIOServicePlane` from the display's `IODisplayLocation` to its `External` `DCPAVServiceProxy`, then `IOAVServiceCreateWithService` |
| Read current EDID | `IOAVServiceCopyEDID` |
| Apply override | `IOAVServiceSetVirtualEDIDMode(av, 1, edidData)` |
| Reset to factory | `IOAVServiceSetVirtualEDIDMode(av, 0, NULL)` |

`vedid aspect` reads the factory EDID, rewrites the image-size fields in the base
preferred detailed-timing descriptor, the base "max image size" cm bytes, and any
CTA-861 extension DTDs to the target ratio (preserving the vertical dimension),
recomputes the block checksums, and applies the result.

Signatures were recovered by disassembling BetterDisplay and cross-checking
[waydabber/m1ddc](https://github.com/waydabber/m1ddc), then validated live on an
M3 Pro / macOS 26.5.1. These are **private, undocumented APIs** and may change in
future macOS releases.

## License

MIT — see [LICENSE](LICENSE).
