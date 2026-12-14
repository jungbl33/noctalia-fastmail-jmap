# noctalia-jmap-mail-notifier

[Noctalia](https://github.com/noctalia-dev/noctalia) plugin (`jungbl33/jmap-mail-notifier`)
for standard RFC 8620/8621 JMAP email servers.

This plugin is a **new-mail notifier, bar unread badge, and quick triage panel**
— not a mail client. It pushes desktop notifications, tracks unread Inbox counts
across suspend/reboot, lets you mark individual messages as read, and hands off
reading and replying to your preferred webmail or external mail app.

Works with any RFC 8620/8621 JMAP server (such as Fastmail, Stalwart, Cyrus, or
Apache James) with zero external dependencies — uses EventSource (SSE) push when
available, falls back to polling otherwise, and pauses automatically when
Noctalia's `shell.offline_mode` is enabled. IMAP-only providers are not supported
directly (self-hosted JMAP bridges such as `bulwarkmail/legacy-proxy` speak JMAP,
though live bridge interop is not yet verified).

## Installing

### Via Noctalia git plugin source (any Linux distribution)

```sh
noctalia msg plugins source add jmap-mail-notifier git https://github.com/jungbl33/noctalia-jmap-mail-notifier
noctalia msg plugins enable jungbl33/jmap-mail-notifier
```

### Via local checkout

```sh
git clone https://github.com/jungbl33/noctalia-jmap-mail-notifier
noctalia msg plugins source add jmap-mail-notifier path "$PWD/noctalia-jmap-mail-notifier"
noctalia msg plugins enable jungbl33/jmap-mail-notifier
```

### Via Nix flake (`x86_64-linux`, `aarch64-linux`)

- `packages.<system>.default` / `packages.<system>.plugin` — packaged plugin directory (`jmap-mail-notifier/`).
- `checks.<system>.default` — manifest, catalog, translation, README, Luau static analysis, and Luau test suite checks.
- `checks.<system>.formatting` — `nixfmt --check` on `flake.nix`.

## Configuration

See [jmap-mail-notifier/README.md](jmap-mail-notifier/README.md) for settings,
Stalwart + Bulwark onboarding, Home Manager single-source configuration, token
permissions (read-only vs read/write for `Mark as read`), `open_command` /
`open_message_command` presets, and IPC commands.

## Testing

```sh
nix flake check
```

## License

Licensed under the [Blue Oak Model License 1.0.0](LICENSE) (`BlueOak-1.0.0`).
