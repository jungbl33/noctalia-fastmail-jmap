# noctalia-jmap-mail

[Noctalia](https://github.com/noctalia-dev/noctalia) plugin (`jungbl33/jmap-mail`)
for standard RFC 8620/8621 JMAP email servers — live SSE push notifications,
bar unread indicator, persistent catch-up across suspend/reboot, and an in-panel
unread message reader.

Works with any RFC 8620/8621 JMAP server (such as Fastmail, Stalwart, Cyrus, or
Apache James) with zero external dependencies — uses EventSource (SSE) push when
available and automatically falls back to polling otherwise. IMAP-only providers
(such as Gmail, Outlook, iCloud, or Proton Mail) are not supported.

## Installing

### Via Noctalia git plugin source (any Linux distribution)

```sh
noctalia msg plugins source add jmap-mail git https://github.com/jungbl33/noctalia-jmap-mail
noctalia msg plugins enable jungbl33/jmap-mail
```

### Via local checkout

```sh
git clone https://github.com/jungbl33/noctalia-jmap-mail
noctalia msg plugins source add jmap-mail path ./noctalia-jmap-mail
noctalia msg plugins enable jungbl33/jmap-mail
```

### Via Nix flake (`x86_64-linux`, `aarch64-linux`)

- `packages.<system>.default` / `packages.<system>.plugin` — packaged plugin directory (`jmap-mail/`).
- `checks.<system>.default` — manifest, catalog, translation, README, and Luau test suite checks.
- `checks.<system>.formatting` — `nixfmt --check` on `flake.nix`.

## Configuration

See [jmap-mail/README.md](jmap-mail/README.md) for the full list of settings,
authentication modes (Bearer token, HTTP Basic, or secret file), optional
`open_command` integration, and IPC commands.

## Testing

```sh
nix flake check
```

## License

Licensed under the [Blue Oak Model License 1.0.0](LICENSE) (`BlueOak-1.0.0`).
