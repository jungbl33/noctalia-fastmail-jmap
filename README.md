# noctalia-fastmail-jmap

Noctalia plugin (`jungblee/fastmail-jmap`) and companion `aerc-open-mail` helper
for Fastmail JMAP SSE notifications, unread Inbox previews, and direct `:view-uid`
handoff into `aerc` under Niri.

## Flake outputs (`x86_64-linux`)

- `packages.default` / `packages.plugin` — Noctalia plugin directory (`plugin.toml`,
  `service.luau`, `widget.luau`, `panel.luau`, `lib/`, `translations/`).
- `packages.aerc-open-mail` — overridable launcher wrapper (`override { ghosttyExe = ...; aercExe = ...; }`)
  that focuses or launches `aerc` in Ghostty and dispatches `:view-uid` over `aerc`'s IPC socket.
- `checks.default` — manifest verification, `test-aerc-open-mail.py`, and the
  standalone Luau protocol/service/panel test suite (`mail-jmap-test.luau`).

## Building and testing

```sh
nix flake check
```
