# oc-wsl-clipboard-fix

Make a copy made in [opencode](https://opencode.ai) inside WSL actually land in the
**Windows** clipboard — reliably, every time, with no manual step.

---

## The problem

You select some text in opencode's TUI, press <kbd>Ctrl</kbd>+<kbd>V</kbd> in a
Windows application, and… nothing arrives. Or an *older* selection arrives.
Sometimes it works. opencode even shows a reassuring **“Copied to clipboard”**
toast — but that toast lies.

### Why the toast lies

opencode 2.4.3 writes to the clipboard through **two channels at the same
time**, and considers the copy successful if *either* of them claims success:

| Channel | What it does | Why it is unreliable |
|---|---|---|
| **native** (host) | Sets the Linux clipboard (X11 `CLIPBOARD` / Wayland) | The Linux side is fine — but getting it to Windows is not |
| **terminal** | Emits `OSC 52`, asking the terminal to write the Windows clipboard | Works in Windows Terminal, but the terminal may not be WT, and `OSC 52` is size-limited |

The native channel reports `written` as soon as the *Linux* selection is set.
It says nothing about whether the value ever reached Windows.

### Where it actually breaks

The Linux clipboard is mirrored to Windows by **WSLg**, over an RDP clipboard
channel. WSLg's own log admits the failure:

```
[20:19:31.891] RDP clipboard_process_text_utf8 FAILED (0x79eb380015e0:failed): receive (12 bytes)
```

That hop is asynchronous and lossy. It can deliver a **stale** value, or no
value at all — while the toast says everything went fine.

---

## The fix

A small daemon mirrors the Linux clipboard into the Windows clipboard itself,
using the Windows clipboard API directly. **The WSLg bridge is not in the
path any more**, so its flakiness cannot affect you.

```
   opencode TUI                 the daemon                    Windows
  ┌──────────────┐            ┌──────────────────┐          ┌───────────┐
  │  selection   │            │  reads the Linux │          │           │
  │      │       │            │  clipboard       │          │  clipboard│
  │      ▼       │            │       │          │          │     ▲     │
  │ Linux clipboard│──────────▶│  writes via the  │─────────▶│           │
  │              │            │  Win32 API       │          │           │
  └──────────────┘            └──────────────────┘          └───────────┘
                                    no WSLg bridge
```

### What makes it reliable

The daemon is deliberately **quiet**. The Windows clipboard is a *shared,
exclusive* resource: while a process holds it open, any other process's paste
fails with `the clipboard cannot be opened`. A watcher that polls the
clipboard therefore breaks the very thing it is meant to help — including
your own <kbd>Ctrl</kbd>+<kbd>V</kbd>.

So the daemon:

- **watches the clipboard's sequence number** (`GetClipboardSequenceNumber`,
  which does *not* open the clipboard) and only reads the content when the
  number says it changed. When nothing is copied, the Windows clipboard is
  **not touched at all**.
- **uses the Win32 API, not the .NET cmdlets.** `Get-Clipboard` and
  `Set-Clipboard` can block *forever* when the clipboard is busy, which
  wedges the daemon while it holds the clipboard — the worst possible
  outcome. The Win32 calls fail fast, and every attempt has a retry budget.
- **never writes an empty selection** — that would wipe your clipboard.
- **lets a new value settle** for 0.25 s before pushing it, so a
  half-finished selection cannot land as garbage.
- **never clobbers a copy you made on the Windows side.** It tells a stale
  delivery apart from a new copy by whether it has seen the value before.
- **re-asserts** the value if another channel (the WSLg bridge, `OSC 52`)
  lands a stale value over it — but waits first, so a genuine Windows-side
  copy is never mistaken for a stale one.

### Exactly one writer

`OSC 52` lets the *terminal* write the Windows clipboard as well. That is a
second writer, and a late `OSC 52` landing can overwrite the daemon's copy.

The installer turns `OSC 52` **off for the WSL profiles only**:

```jsonc
// Windows Terminal settings.json
{ "name": "Ubuntu-24.04", "source": "Microsoft.WSL",
  "compatibility.allowOSC52": false }
```

This is **not** a machine-wide change: `OSC 52` stays enabled for
Windows-native terminals (PowerShell, cmd, Visual Studio) and for Windows
applications. Since Windows Terminal 1.25, `OSC 52` writes also only apply
while the pane has focus.

The daemon covers everything that sets the Linux clipboard — opencode, vim
with `+clipboard`, tmux, fzf — so nothing is lost.

---

## Requirements

- WSL (WSL1 or WSL2) with **WSLg** — the graphical environment
- `python3`
- Windows PowerShell (present on every Windows install) and working WSL interop
- a Linux clipboard tool: `wl-paste` (from `wl-clipboard`) or `xclip`
- `systemd --user` — optional; without it the daemon can be run by hand

## Install

```sh
git clone git@github.com:tkoziara/oc-wsl-clipboard-fix.git
cd oc-wsl-clipboard-fix
./install.sh
```

Then **restart opencode** — it reads its configuration at startup.

### Options

| Option | Effect |
|---|---|
| `--no-config` | do not touch opencode's `cli.json` |
| `--no-wt` | do not touch Windows Terminal's `settings.json` |
| `--no-start` | install the service but do not start it |
| `--uninstall` | run `uninstall.sh` instead |

## Uninstall

```sh
./uninstall.sh
```

Everything is put back the way it was: the service is stopped and removed,
the daemon is deleted, and `cli.json` and Windows Terminal's `settings.json`
are **restored byte-for-byte** from the backups taken at install time.

| Option | Effect |
|---|---|
| `--purge` | also delete the log and the state files |
| `--keep-config` | leave opencode's `cli.json` alone |
| `--keep-wt` | leave Windows Terminal's `settings.json` alone |

## Disabling it without uninstalling

The daemon is a service, so it can simply be switched off:

```sh
systemctl --user disable --now opencode-clipmirror.service
```

That stops the mirroring but leaves everything installed — the quickest way
to check whether the daemon is the thing you want. To switch it back on:

```sh
systemctl --user enable --now opencode-clipmirror.service
```

## What gets installed

| Path | What |
|---|---|
| `~/.local/bin/opencode-clipmirror` | the daemon |
| `~/.config/systemd/user/opencode-clipmirror.service` | the systemd user service |
| `~/.local/state/opencode/clipmirror.log` | the log (never contains clipboard contents) |
| `~/.local/state/opencode/clipmirror.state` | digests only — never raw clipboard text |
| `~/.local/state/opencode/clipmirror-backups/` | the pristine copies of the files the installer touched |

Nothing is written outside your home directory, except the PowerShell bridge
script in the Windows temp directory (`%LOCALAPPDATA%\Temp`), which is
removed on uninstall.

## Verifying it works

```sh
~/.local/bin/opencode-clipmirror --status     # what each layer holds right now
~/.local/bin/opencode-clipmirror --selftest   # the regression suite
tail -f ~/.local/state/opencode/clipmirror.log
```

The log records every push:

```
pushed 14B x11= wl=d7f78058c927a4c0 verified=exact
```

`verified=exact` means the value was read back from the Windows clipboard
and matched byte for byte. The clipboard's *content* is deliberately **not**
logged — the log is a file on disk, and the clipboard can hold anything (a
password, a token, a line of private code). The digests identify the value
without disclosing it.

To check it by hand: select some text in opencode, then paste it into a
Windows application — no <kbd>Ctrl</kbd>+<kbd>C</kbd> in between.

## Troubleshooting

**Nothing happens at all.**
Check that the service is running and that the log says it started:

```sh
systemctl --user status opencode-clipmirror.service
journalctl --user -u opencode-clipmirror.service -n 50
```

**The service starts but nothing is pushed.**
The daemon needs to see the Linux clipboard. `--status` shows what it can
read; if the Wayland line is empty, the graphical session is probably not
running (`echo $WAYLAND_DISPLAY`).

**A copy lands but then gets replaced.**
Something else is writing the Windows clipboard. In Windows Terminal, check
that `compatibility.allowOSC52` is `false` on your WSL profile.

**Pasting into a Windows app fails with “the clipboard cannot be opened”.**
Something is holding the Windows clipboard open. The daemon never holds it
for long, but a clipboard manager or another WSL program might.

**`powershell.exe` does not work.**
The WSL interop is broken — check that `/mnt/c/Windows/System32` is
reachable and that `wsl.exe` starts.

## How it works, in more detail

### The Linux side

The clipboard is read over **Wayland** (`wl-paste`) rather than X11
(`xclip`). Both see the same clipboard, but every `xclip -o` is a selection
request that WSLg's `weston` logs — about 88 000 lines an hour. `wl-paste`
reads the same clipboard without touching the X server, so the log stays
quiet. X11 is used only as a fallback.

### The Windows side

The Windows clipboard is driven through **one persistent PowerShell
process**. Starting PowerShell costs ~500 ms, which is far too slow for a
clipboard that is checked several times a second; the persistent process
answers in a few milliseconds.

The payload travels as **base64 over stdin** and is decoded as UTF-8 on the
Windows side, so no character is mangled by the console code page and there
is no command-line length limit. Verified byte-exact for multi-line text,
em dashes, Polish diacritics, CJK and box-drawing characters.

### Safety invariants

1. Only a **changed, non-empty** Linux selection is pushed.
2. The payload is transferred as base64 and decoded as UTF-8 — byte-exact.
3. Every push is verified by reading the Windows clipboard back.
4. The clipboard is only **read** when it actually changed.
5. A copy made on the Windows side is never clobbered.
6. The raw clipboard content is never written to disk — only digests.
7. **Binary content is never pushed.** WSLg offers an image on the clipboard
   as `text/plain;charset=utf-8`, with the raw bitmap as the bytes. Decoded
   leniently that is half a megabyte of mojibake, and pushing it replaces the
   image on the Windows clipboard with garbage. A payload is accepted only if
   it decodes as UTF-8 and carries no NUL byte — so copying a screenshot in
   Windows leaves it intact.

### An image on the clipboard

The daemon mirrors **text**. An image that is copied on the Windows side
travels into the Linux clipboard through WSLg as raw bytes; the daemon
recognises that as "not text" and leaves the Windows clipboard alone.

Getting an image *into* opencode is a different job, and has its own tool:
[`paste-image`](https://github.com/tkoziara/oc-wsl-tools) — see
[oc-wsl-tools](https://github.com/tkoziara/oc-wsl-tools).

## Development

```sh
~/.local/bin/opencode-clipmirror --selftest   # the regression suite
python3 -m py_compile opencode-clipmirror     # syntax check
```

The daemon is a single self-contained Python file with no third-party
dependencies. `install.sh` and `uninstall.sh` are plain Bash and use
`python3` for the JSON edits, so `jq` is not needed.

## License

Apache License 2.0 — see [LICENSE](LICENSE).
