# JMAP Mail Notifier

Desktop notifications, bar unread badge, and quick single-message triage for any
RFC 8620/8621 JMAP mail server (such as Fastmail, Stalwart, Cyrus, or Apache
James) with live EventSource (SSE) push, automatic polling fallback, and
persistent catch-up across suspend and reboot.

JMAP Mail Notifier is **not a mail client** — it shows unread previews and lets
you mark individual messages as read, while opening your webmail or external
mail app whenever you want to read full messages or reply.

IMAP-only providers without JMAP support (such as Gmail, Outlook, iCloud, or
Proton Mail) are not supported.

## Plugin

| Field | Value |
| --- | --- |
| ID | `jungbl33/jmap-mail-notifier` |
| Entries | Bar widget: `inbox`; panel: `inbox-panel`; service: `jmap-notify` |
| Plugin API | `56` |
| License | `BlueOak-1.0.0` |

## Usage

1. Enable `jungbl33/jmap-mail-notifier` in Noctalia Settings and open its plugin settings.
2. Set `session_url` to your JMAP server's **direct** HTTPS session endpoint
   (redirects from `/.well-known/jmap` are not followed to prevent credential
   leakage):
   - **Fastmail**: `https://api.fastmail.com/jmap/session` with `auth_mode` set to `Bearer token`.
   - **Stalwart / Cyrus / Apache James**: your server's direct session URL
     (typically `https://<host>/jmap/session`), with `auth_mode` set to
     `HTTP Basic` (`username` + app password) or `Bearer token` if using OAuth/JWT.
3. Enter your token or password in `api_token` (or point `token_file` at a
   read-only secret file):
   - **Read-only `Mail` scope**: enables new-mail notifications, bar unread badge,
     and inbox preview list.
   - **Read/Write `Mail` scope**: additionally enables single-message **Mark as read**
     on panel rows and single-email notification toasts.
4. Optionally set `open_command` to your webmail URL or mail app (see presets below).
5. Add the `inbox` bar widget to your bar, or toggle the panel directly via IPC:

```sh
noctalia msg panel-toggle jungbl33/jmap-mail-notifier:inbox-panel
```

Left-click the bar widget to toggle the unread panel; right-click to force an
immediate sync.

- **With `open_command` set**: clicking a panel row or a single-email notification
  opens your configured webmail or mail app (and closes the panel).
- **With `open_command` empty**: clicking a notification opens the panel, and
  clicking a row toggles an inline expansion showing the full subject, untruncated
  server preview (up to 256 characters), and full timestamp.
- **Mark as read**: explicit single-message action only (never automatic on open
  or dismiss). When credentials are read-only, the action hides automatically
  without interrupting notifications or sync.

## `open_command` Presets

Copy any of these directly into `open_command`:

| Client | `open_command` value | Notes |
| --- | --- | --- |
| Fastmail webmail | `https://app.fastmail.com/mail/Inbox/` | Single `https://` URLs are automatically launched with `xdg-open`. |
| Roundcube / SnappyMail / Stalwart webmail | `https://mail.example.com/` | Replace with your server's webmail URL. |
| Thunderbird | `thunderbird` | Opens or focuses Thunderbird. |
| Geary / Evolution / KMail | `geary`, `evolution`, or `kmail` | Launches your GUI mail client directly. |
| aerc (terminal) | `xdg-terminal-exec -- aerc` | Or specify your terminal directly: `ghostty -e aerc` or `foot -e aerc`. |
| Custom opener (advanced) | `mail-opener -- {id}` | `{id}` is substituted with the validated JMAP email ID (ASCII `[A-Za-z0-9_-]`). |

`open_command` is split into arguments directly **without invoking a shell** —
shell pipes, redirects, and variable expansion are not supported.

## Settings

| Setting | Type | Default | Description |
| --- | --- | --- | --- |
| `session_url` | `string` | `""` | Direct HTTPS URL of the JMAP session endpoint. Non-HTTPS URLs are rejected before credentials are sent. |
| `auth_mode` | `select` | `"bearer"` | `bearer` (`Authorization: Bearer`) or `basic` (HTTP Basic with `username` + password). |
| `username` | `string` | `""` | Account username or email address (shown only when `auth_mode` is `basic`). |
| `api_token` | `string` (`secret`) | `""` | API token or app password. Read-only `Mail` scope covers notifications/badge/previews; read/write `Mail` scope enables `Mark as read`. Ignored when `token_file` is set. |
| `token_file` | `file` (advanced) | `""` | Optional path to a file whose first non-blank line is the token or password (later lines, such as `pass` metadata, are ignored). Takes precedence over `api_token` and reloads after HTTP 401 or a sync/SSE 403; a 403 on `Mark as read` disables writes for the session. |
| `account_label` | `string` | `""` | Optional display name for tooltips, panel header, and summary notifications. Defaults to the JMAP session account name. |
| `poll_fallback_seconds` | `int` (advanced) | `300` | Sync interval in seconds (`30`–`3600`). Used both as a safety poll with SSE and as the main sync interval if the server does not support SSE push. |
| `max_notifications_per_sync` | `int` (advanced) | `25` | Maximum desktop notifications per sync (`1`–`100`), including any overflow summary toast. |
| `open_command` | `string` | `""` | Optional webmail `https://` URL or external mail client command executed directly without a shell (optional `{id}` placeholder). Leave empty to expand previews inline in the panel. |

## IPC

Trigger an immediate sync from a keybind or script:

```sh
noctalia msg plugin jungbl33/jmap-mail-notifier:jmap-notify all sync
```

## Notes

- **Network access**: Connects only to the configured HTTPS `session_url` and the HTTPS `apiUrl` (and optional `eventSourceUrl`) returned in the JMAP session object. If `eventSourceUrl` is omitted or returns HTTP `404`/`405`/`501`, the plugin automatically switches to polling mode.
- **Persistent state**: Stores the session host/port, account ID, last synced JMAP `Email` state cursor, Inbox mailbox ID, and up to 500 notified email IDs in `state.json` under the plugin data directory (`noctalia.pluginDataDir()`). URL paths/queries and email bodies are never written to disk.
- **Spawned processes**: None by default. External processes run only when `open_command` is explicitly configured.
