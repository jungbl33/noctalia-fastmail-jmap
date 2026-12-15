# JMAP Mail Notifier

A [Noctalia](https://noctalia.dev) desktop shell plugin (`jungbl33/jmap-mail-notifier`) that watches the Inbox of one RFC 8620/8621 JMAP mail account. It displays your unread count in the bar, sends desktop notifications when new mail arrives, and lists unread messages in a quick-triage panel where you can mark individual messages as read.

This plugin is not a mail client. To read full messages or reply, click a message or notification to open your webmail or external mail app.

## What you get

- **Bar widget (`inbox`):** Shows your Inbox unread count. Left-click to toggle the panel, right-click to sync now, and hover for account, status, and latest subject.
- **Notifications (`jmap-notify`):** Desktop alerts with sender, subject, and short preview for newly arrived unread mail. Click to open your mail app or webmail, or choose **Mark read**.
- **Panel (`inbox-panel`):** Lists up to 25 of your newest unread messages with a per-message **Mark as read** button, or inline preview expansion when no external opener is set.
- **Sync:** Uses EventSource (SSE) push when your server supports it, automatically falls back to polling otherwise, and pauses during system suspend and Noctalia's Offline Mode.

## Requirements

- Noctalia with plugin API 56 or newer.
- An account on an RFC 8620/8621 JMAP server reachable over HTTPS (such as Fastmail, Stalwart, Cyrus, or Apache James). IMAP-only providers are not supported directly unless fronted by an external HTTPS JMAP bridge.
- A bearer token or HTTP Basic username and app password. Read-only access covers the badge, previews, and notifications; **Mark as read** requires write access.
- `xdg-open` (usually from `xdg-utils`) if you configure standalone `https://` webmail URLs.

## Install

With Noctalia running, add this repository as a plugin source and enable the plugin:

```sh
noctalia msg plugins source add jmap-mail git https://github.com/jungbl33/noctalia-jmap-mail-notifier
noctalia msg plugins enable jungbl33/jmap-mail-notifier
```

`jmap-mail` is a local name for the source; you can pick another. You can also add the repository URL and enable the plugin in **Settings → Plugins**.

### First setup

1. Add the **JMAP Mail Notifier** (`inbox`) widget to your bar in **Settings → Bar**.
2. Click the widget and choose **Open settings**.
3. Enter your server's direct HTTPS **JMAP session URL** (redirects from `/.well-known/jmap` are not followed).
4. Choose **Bearer token** or **HTTP Basic** and enter your credentials.
5. Optionally set **Mail app or webmail URL** to open your inbox or mail client on click.

The first sync populates the count and panel without notifying you about existing unread mail. Notifications start with newly arriving messages.

See [jmap-mail-notifier/README.md](jmap-mail-notifier/README.md) for full documentation: finding your session URL, every setting (including token files and per-message deep links), IPC keybinds, privacy, and troubleshooting.

## Update or remove

Noctalia updates Git plugin sources automatically in the background. To update immediately:

```sh
noctalia msg plugins update jmap-mail
```

To remove the plugin and its source:

```sh
noctalia msg plugins source remove jmap-mail
```

Settings and saved tokens remain on disk after removal. Clear **API token / password** first if you want to erase a token stored in Noctalia settings.

## Nix / Home Manager

This repository exposes `packages.<system>.default` (and `plugin`) for `x86_64-linux` and `aarch64-linux`. With Noctalia's Home Manager module, you can pin this repository as a `path` source:

```nix
# flake.nix
inputs.jmap-mail-notifier = {
  url = "github:jungbl33/noctalia-jmap-mail-notifier";
  flake = false;
};
```

```nix
# Home Manager configuration
programs.noctalia = {
  extraPackages = [ pkgs.xdg-utils ];
  settings = {
    plugins = {
      enabled = [ "jungbl33/jmap-mail-notifier" ];
      source = [
        {
          name = "jmap-mail";
          kind = "path";
          location = "${inputs.jmap-mail-notifier}";
        }
      ];
    };
    plugin_settings."jungbl33/jmap-mail-notifier" = {
      session_url = "https://mail.example.com/jmap/session";
      token_file = "/run/secrets/jmap-token";
      open_command = "https://webmail.example.com/";
    };
  };
};
```

- Setting `plugins.source` replaces Noctalia's default sources; list any other sources you use alongside it.
- Prefer `token_file` over `api_token` in Nix configurations so secrets are never copied into the world-readable Nix store.
- Noctalia does not auto-update `path` sources; update with `nix flake update jmap-mail-notifier` and rebuild.

## Development

The plugin lives in [jmap-mail-notifier/](jmap-mail-notifier) and its tests live in [tests/](tests). `catalog.toml` indexes the plugin for Noctalia Git sources and must stay in sync with `jmap-mail-notifier/plugin.toml`.

To develop from a local checkout (Noctalia hot-reloads `.luau` edits):

```sh
noctalia msg plugins source add jmap-mail-dev path "$PWD"
noctalia msg plugins enable jungbl33/jmap-mail-notifier
```

Run checks locally:

```sh
nix flake check --print-build-logs
noctalia plugins lint ./jmap-mail-notifier
```

## License

Licensed under the [Blue Oak Model License 1.0.0](LICENSE) (`BlueOak-1.0.0`).
