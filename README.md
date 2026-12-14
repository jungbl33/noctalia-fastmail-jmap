# noctalia-jmap-mail-notifier

[Noctalia](https://github.com/noctalia-dev/noctalia) plugin (`jungbl33/jmap-mail-notifier`)
for standard RFC 8620/8621 JMAP email servers.

This plugin is a **new-mail notifier, bar unread badge, and quick triage panel**
— not a mail client. It pushes desktop notifications, tracks unread Inbox counts
across suspend/reboot, lets you mark individual messages as read, and hands off
reading and replying to your preferred webmail or external mail app.

Works with any RFC 8620/8621 JMAP server (such as Fastmail, Stalwart, Cyrus, or
Apache James) with zero external dependencies — uses EventSource (SSE) push when
available and automatically falls back to polling otherwise. IMAP-only providers
(such as Gmail, Outlook, iCloud, or Proton Mail) are not supported.

## Installing

### Via Noctalia git plugin source (any Linux distribution)

```sh
noctalia msg plugins source add jmap-mail-notifier git https://github.com/jungbl33/noctalia-jmap-mail-notifier
noctalia msg plugins enable jungbl33/jmap-mail-notifier
```

### Via local checkout

```sh
git clone https://github.com/jungbl33/noctalia-jmap-mail-notifier
noctalia msg plugins source add jmap-mail-notifier path ./noctalia-jmap-mail-notifier
noctalia msg plugins enable jungbl33/jmap-mail-notifier
```

### Via Nix flake (`x86_64-linux`, `aarch64-linux`)

- `packages.<system>.default` / `packages.<system>.plugin` — packaged plugin directory (`jmap-mail-notifier/`).
- `checks.<system>.default` — manifest, catalog, translation, README, and Luau test suite checks.
- `checks.<system>.formatting` — `nixfmt --check` on `flake.nix`.

## Configuration

See [jmap-mail-notifier/README.md](jmap-mail-notifier/README.md) for settings,
token permissions (read-only vs read/write for `Mark as read`), ready-to-copy
`open_command` presets for webmail/GUI/TUI clients, and IPC commands.

## Testing

```sh
nix flake check
```

## License

Licensed under the [Blue Oak Model License 1.0.0](LICENSE) (`BlueOak-1.0.0`).
