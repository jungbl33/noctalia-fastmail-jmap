# JMAP Mail Notifier

Desktop notifications, bar unread badge, and quick single-message triage for any
RFC 8620/8621 JMAP mail server (such as Fastmail, Stalwart, Cyrus, or Apache
James) with live EventSource (SSE) push, automatic polling fallback, and
persistent catch-up across suspend and reboot.

JMAP Mail Notifier is **not a mail client** — it shows unread previews and lets
you mark individual messages as read, while opening your webmail or external
mail app whenever you want to read full messages or reply.

IMAP-only providers without JMAP support (such as Gmail, Outlook, iCloud, or
Proton Mail) are not supported directly. Self-hosted JMAP-to-IMAP bridges
(such as [`bulwarkmail/legacy-proxy`](https://github.com/bulwarkmail/legacy-proxy))
speak RFC 8620/8621 JMAP, though live bridge interoperability has not yet been
verified with this plugin.

## Plugin

| Field | Value |
| --- | --- |
| ID | `jungbl33/jmap-mail-notifier` |
| Entries | Bar widget: `inbox`; panel: `inbox-panel`; service: `jmap-notify` |
| Plugin API | `56` |
| License | `BlueOak-1.0.0` |

## Requirements

- An RFC 8620/8621 JMAP mail server reachable over HTTPS (such as Fastmail,
  Stalwart, Cyrus, or Apache James).
- `xdg-open` on `PATH` if you set `open_command` or `open_message_command` to a
  standalone `https://` webmail URL (the plugin spawns no external processes by
  default, and custom desktop/terminal mail commands do not require `xdg-open`).

## Usage

1. Enable `jungbl33/jmap-mail-notifier` in Noctalia Settings and open its plugin settings.
2. Set `session_url` to your JMAP server's **direct** HTTPS session endpoint
   (redirects from `/.well-known/jmap` are not followed to prevent credential
   leakage):
   - **Fastmail**: `https://api.fastmail.com/jmap/session` with `auth_mode` set to `Bearer token`.
   - **Stalwart (including with Bulwark webmail)**: point `session_url` at your
     **Stalwart** server (`https://mail.example.com/jmap/session`), not the
     Bulwark webmail URL. Use either a dedicated Stalwart **App Password**
     (`HTTP Basic` + `token_file`, recommended when MFA is enabled) or a scoped
     **API Key** (`Bearer token`).
   - **Cyrus / Apache James**: your server's direct session URL with `HTTP Basic`
     or `Bearer token`.
3. Enter your token or password in `api_token` (or prefer `token_file` pointing
   at a read-only secret file, since Noctalia plugin settings are stored in TOML):
   - **Read-only mail access**: enables new-mail notifications, bar unread badge,
     and inbox preview list.
   - **Read/Write mail access**: additionally enables single-message **Mark as read**
     on panel rows and single-email notification toasts.
4. Optionally set `open_command` (your inbox URL or mail app) and, for webmail
   clients with JMAP message deep links such as Bulwark, `open_message_command`
   (see presets below).
5. Add the `inbox` bar widget to your bar, or toggle the panel directly via IPC:

```sh
noctalia msg panel-toggle jungbl33/jmap-mail-notifier:inbox-panel
```

Left-click the bar widget to toggle the unread panel; right-click to force an
immediate sync.

- **With `open_command` / `open_message_command` set**: clicking the panel header
  button (shown when `open_command` is valid and does not require `{id}`) opens
  `open_command` and closes the panel; clicking a panel row opens
  `open_message_command` (falling back to `open_command` when blank) and closes
  the panel; clicking a single-email notification launches the same message opener
  directly (or toggles the panel if no usable opener is configured).
- **With no usable message opener**: clicking a notification opens the panel, and
  clicking a row toggles an inline expansion showing the full subject, untruncated
  server preview (up to 256 characters), and full timestamp.
- **Mark as read**: explicit single-message action only (this plugin never marks
  messages read on open or dismiss, though your external mail app may). When
  credentials are read-only, the action hides automatically without interrupting
  notifications or sync.

## `open_command` & `open_message_command` Presets

Copy any of these directly into `open_command` (and optionally `open_message_command`):

| Client | `open_command` | `open_message_command` (optional) | Notes |
| --- | --- | --- | --- |
| Bulwark webmail (Stalwart) | `https://webmail.example.com/mail/folder/inbox` | `https://webmail.example.com/mail/message/{id}` | Single-account Bulwark logins; for multiple logins, append `?account=<localId>` (Bulwark's local account ID, not the JMAP `accountId`) to both URLs. Disable Bulwark's browser notifications if you want this plugin to own desktop alerts. |
| Fastmail webmail | `https://app.fastmail.com/mail/Inbox/` | *(empty)* | Single `https://` URLs are automatically launched with `xdg-open`. |
| Roundcube / SnappyMail | `https://mail.example.com/` | *(empty)* | Replace with your server's webmail URL. |
| Thunderbird | `thunderbird` | *(empty)* | Opens or focuses Thunderbird. |
| Geary / Evolution / KMail | `geary`, `evolution`, or `kmail` | *(empty)* | Launches your GUI mail client directly. |
| aerc (terminal) | `xdg-terminal-exec -- aerc` | *(empty)* | Or specify your terminal directly: `ghostty -e aerc` or `foot -e aerc`. |
| Custom opener (advanced) | `mail-opener` | `mail-opener -- {id}` | `{id}` is substituted with the validated JMAP email ID (ASCII `[A-Za-z0-9_-]`). |

Both `open_command` and `open_message_command` are split into arguments directly
**without invoking a shell** — shell pipes, redirects, and variable expansion are
not supported. Standalone `https://` URLs are passed to `xdg-open`; malformed
URLs, non-HTTPS schemes, and `{id}` in the executable or URL hostname are
rejected.

## Declarative NixOS / Home Manager Example

To avoid duplicating account URLs and usernames across Bulwark, Noctalia's built-in
CalDAV calendar service, and this plugin, derive non-secret identity fields from one
shared Nix block while keeping separate least-privilege secret files per consumer
(supplying the secret at runtime outside the Nix store):

```nix
{ config, ... }:
let
  account = config.accounts.email.accounts.personal;
  webmail = "https://webmail.example.com";
in
{
  accounts.email.accounts.personal = {
    primary = true;
    address = "alice@example.com";
    realName = "Alice";
    # Direct session endpoint (do not use /.well-known/jmap).
    jmap.sessionUrl = "https://mail.example.com/jmap/session";
  };

  programs.noctalia.enable = true;
  programs.noctalia.settings.plugin_settings."jungbl33/jmap-mail-notifier" = {
    session_url = account.jmap.sessionUrl;
    auth_mode = "basic";
    username = account.address;
    token_file = "/run/secrets/jmap-notifier-token";
    open_command = "${webmail}/mail/folder/inbox";
    open_message_command = "${webmail}/mail/message/{id}";
  };
}
```

Note that settings edited in Noctalia's GUI (`settings.toml`) override declarative
`config.toml` values.

## Settings

| Setting | Type | Default | Description |
| --- | --- | --- | --- |
| `session_url` | `string` | `""` | Direct HTTPS URL of the JMAP session endpoint. Non-HTTPS URLs are rejected before credentials are sent. |
| `auth_mode` | `select` | `"bearer"` | `bearer` (`Authorization: Bearer`) or `basic` (HTTP Basic with `username` + password). |
| `username` | `string` | `""` | Account username or email address (shown only when `auth_mode` is `basic`). |
| `api_token` | `string` (`secret`) | `""` | API token or app password. Read-only mail access covers notifications/badge/previews; read/write access enables `Mark as read`. Ignored when `token_file` is set. |
| `token_file` | `file` (advanced) | `""` | Optional path to a file whose first non-blank line is the token or password (later lines, such as `pass` metadata, are ignored). Takes precedence over `api_token` and reloads after HTTP 401 or a sync/SSE 403; a 403 on `Mark as read` disables writes for the session. |
| `account_label` | `string` | `""` | Optional display name for tooltips, panel header, and summary notifications. Defaults to the JMAP session account name. |
| `poll_fallback_seconds` | `int` (advanced) | `300` | Sync interval in seconds (`30`–`3600`). Used both as a safety poll with SSE and as the main sync interval if the server does not support SSE push. |
| `max_notifications_per_sync` | `int` (advanced) | `25` | Maximum desktop notifications per sync (`1`–`100`), including any overflow summary toast. |
| `open_command` | `string` | `""` | Optional webmail `https://` URL or external mail client command executed directly without a shell (optional `{id}` placeholder). Used for the panel header button and as fallback when `open_message_command` is empty. |
| `open_message_command` | `string` (advanced) | `""` | Optional `https://` deep-link URL or command (supporting `{id}`) used for clicking a panel row or single-email notification. Falls back to `open_command` when empty. |

## IPC

Trigger an immediate sync from a keybind or script:

```sh
noctalia msg plugin jungbl33/jmap-mail-notifier:jmap-notify all sync
```

## Notes

- **Network access & offline mode**: Connects only to the configured HTTPS `session_url` and the HTTPS `apiUrl` (and optional `eventSourceUrl`) returned in the JMAP session object. If `eventSourceUrl` is omitted or returns HTTP `404`/`405`/`501`, the plugin automatically switches to polling mode. Enabling Noctalia's `shell.offline_mode` pauses SSE, polling, and `Mark as read` while keeping your last unread list visible, and runs a catch-up sync once offline mode is turned off.
- **Persistent state & history recovery**: Stores the session host/port, account ID, last synced JMAP `Email` state cursor, Inbox mailbox ID, and up to 500 notified email IDs in `state.json` under the plugin data directory (`noctalia.pluginDataDir()`). If the server reports `cannotCalculateChanges`, the unread count and preview list are resynced without emitting unproven historical notifications. URL paths/queries and email bodies are never written to disk.
- **Spawned processes**: None by default. External processes run only when `open_command` or `open_message_command` is explicitly configured.
