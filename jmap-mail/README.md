# JMAP Mail

Desktop notifications, bar unread badge, and an inbox preview panel for any
RFC 8620/8621 JMAP mail server (such as Fastmail, Stalwart, Cyrus, or Apache
James) with live EventSource (SSE) push, automatic polling fallback, and
persistent catch-up across suspend and reboot.

IMAP-only providers without JMAP support (such as Gmail, Outlook, iCloud, or
Proton Mail) are not supported.

## Plugin

| Field | Value |
| --- | --- |
| ID | `jungbl33/jmap-mail` |
| Entries | Bar widget: `inbox`; panel: `inbox-panel`; service: `jmap-notify` |
| Plugin API | `56` |
| License | `BlueOak-1.0.0` |

## Usage

1. Enable `jungbl33/jmap-mail` in Noctalia Settings and open its plugin settings.
2. Set `session_url` to your JMAP server's **direct** HTTPS session endpoint
   (redirects from `/.well-known/jmap` are not followed to prevent credential
   leakage):
   - **Fastmail**: `https://api.fastmail.com/jmap/session` (create a read-only
     API token with `Mail` scope, keep `auth_mode` on `Bearer token`).
   - **Stalwart / Cyrus / Apache James**: your server's direct session URL
     (typically `https://<host>/jmap/session`), with `auth_mode` set to
     `HTTP Basic` (`username` + app password) or `Bearer token` if using OAuth/JWT.
3. Enter your token or password in `api_token` (or point `token_file` at a
   read-only secret file).
4. Add the `inbox` bar widget to your bar, or toggle the panel directly via IPC:

```sh
noctalia msg panel-toggle jungbl33/jmap-mail:inbox-panel
```

Left-click the bar widget to toggle the inbox panel; right-click to force an
immediate sync. Clicking a message row loads and displays the full text body
inside the panel.

## Settings

| Setting | Type | Default | Description |
| --- | --- | --- | --- |
| `session_url` | `string` | `""` | Direct HTTPS URL of the JMAP session endpoint. Non-HTTPS URLs are rejected before credentials are sent. |
| `auth_mode` | `select` | `"bearer"` | `bearer` (`Authorization: Bearer`) or `basic` (HTTP Basic with `username` + password). |
| `username` | `string` | `""` | Account username or email address (shown only when `auth_mode` is `basic`). |
| `api_token` | `string` (`secret`) | `""` | API token or app password. Ignored when `token_file` is set. |
| `token_file` | `file` (advanced) | `""` | Optional path to a file containing the token or password. Takes precedence over `api_token` and reloads automatically after HTTP 401/403 rotation. |
| `account_label` | `string` | `""` | Optional display name for tooltips, panel header, and summary notifications. Defaults to the JMAP session account name. |
| `poll_fallback_seconds` | `int` (advanced) | `300` | Sync interval in seconds (`30`–`3600`). Used both as a safety poll with SSE and as the main sync interval if the server does not support SSE push. |
| `max_notifications_per_sync` | `int` (advanced) | `25` | Maximum desktop notifications per sync (`1`–`100`), including any overflow summary toast. |
| `open_command` | `string` (advanced) | `""` | Optional external mail client or webmail launcher executed directly without a shell. `{id}` is replaced with the validated JMAP email ID (for example, `thunderbird`, `xdg-open https://app.fastmail.com/mail/Inbox/`, or `my-opener -- {id}`). Leave empty to read messages inside the panel. |

## IPC

Trigger an immediate sync from a keybind or script:

```sh
noctalia msg plugin jungbl33/jmap-mail:jmap-notify all sync
```

## Notes

- **Network access**: Connects only to the configured HTTPS `session_url` and the HTTPS `apiUrl` (and optional `eventSourceUrl`) returned in the JMAP session object. If `eventSourceUrl` is omitted or returns HTTP `404`/`405`/`501`, the plugin automatically switches to polling mode.
- **Persistent state**: Stores the last synced JMAP `Email` state cursor, Inbox mailbox ID, and up to 500 notified email IDs in `state.json` under the plugin data directory (`noctalia.pluginDataDir()`). No email bodies are written to disk.
- **Spawned processes**: None by default. External processes run only when `open_command` is explicitly configured.
