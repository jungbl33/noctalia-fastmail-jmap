# JMAP Mail Notifier

JMAP Mail Notifier watches the Inbox of one RFC 8620/8621 JMAP mail account. It displays your unread count in the Noctalia bar, sends desktop notifications for newly arrived mail, and lists unread messages in a panel where you can mark individual messages as read.

This plugin is not a mail client. To read full messages or reply, click a message or notification to open your webmail or external mail app. IMAP-only providers (such as Gmail, Outlook, iCloud, or Proton Mail) are not supported directly unless fronted by an external HTTPS JMAP bridge.

## Plugin

| Field | Value |
| --- | --- |
| ID | `jungbl33/jmap-mail-notifier` |
| Entries | Bar widget: `inbox`; panel: `inbox-panel`; service: `jmap-notify` |
| Plugin API | `56` |
| License | `BlueOak-1.0.0` |

## Requirements

- Noctalia with plugin API 56 or newer.
- A direct HTTPS RFC 8620/8621 JMAP server with a primary mail account and an Inbox (such as Fastmail, Stalwart, Cyrus, or Apache James). The server must allow at least two method calls per request (`maxCallsInRequest >= 2`) and present a TLS certificate your system trusts.
- A bearer token or HTTP Basic username and app password. Read-only access is enough for the badge, previews, and notifications; **Mark as read** requires write access.
- `xdg-open` (usually provided by `xdg-utils`) on `PATH` if you set `open_command` or `open_message_command` to a standalone `https://` URL. No external processes are spawned by default, and custom desktop or terminal commands do not require `xdg-open`.

## Usage

### First setup

1. Enable `jungbl33/jmap-mail-notifier` and add the `inbox` widget to your bar in **Settings → Bar**.
2. Click the widget and choose **Open settings**.
3. Enter your server's direct HTTPS **JMAP session URL**.
4. Choose **Bearer token** or **HTTP Basic** and enter your credentials.
5. Optionally set **Mail app or webmail URL** to choose what opens when you click mail.

The first sync populates your unread count and panel list without sending notifications for existing unread mail. Notifications begin with newly created unread messages in your Inbox.

### Session URL

Enter the server's final HTTPS session endpoint, for example `https://api.fastmail.com/jmap/session` for Fastmail or `https://mail.example.com/jmap/session` for self-hosted servers (such as Stalwart, Cyrus, or Apache James).

Redirects from `/.well-known/jmap` are not followed so credentials are never forwarded across redirects. To find the final endpoint for a domain, run:

```sh
curl -sL -o /dev/null -w '%{url_effective}\n' https://mail.example.com/.well-known/jmap
```

### Bar widget

The `inbox` widget shows an icon and your total unread count (or only the icon when zero messages are unread). A dimmed icon indicates that setup is incomplete or syncing is paused or retrying; any count shown alongside it is the last known count.

| Action | Result |
| --- | --- |
| Left click | Open or close the unread panel. |
| Right click | Trigger an immediate sync (ignored while offline or suspended). |
| Hover | Show account name, unread count, sync status, any error detail, and latest unread subject. |

### Panel

`inbox-panel` shows up to 25 of your newest unread Inbox messages (newest first) and notes how many additional unread messages exist beyond the preview list.

- The header provides **Sync now** and, when `open_command` is valid and does not require `{id}`, **Open mail**.
- Each row provides a single-message **Mark as read** button when your credentials allow writes. If the server reports read-only access, the button hides automatically without disrupting notifications or syncing.
- Clicking a row opens your configured message opener (or inbox opener) and closes the panel. If no opener is configured, clicking a row expands or collapses its full subject, server preview (up to 256 characters), and full timestamp inline.

To toggle the panel from a keybind or terminal:

```sh
noctalia msg panel-toggle jungbl33/jmap-mail-notifier:inbox-panel
```

### Notifications

The `jmap-notify` service alerts you for newly created unread messages in your Inbox (drafts are excluded). Marking an older Inbox message unread updates the unread count without firing a new-mail alert.

- Individual notifications show sender, subject, and a short preview. Clicking one opens your configured message opener, or toggles the panel if none is configured. **Mark read** appears when write access is available.
- Summary notifications always toggle the panel.
- Mail arriving while Noctalia is closed or your machine is suspended notifies on the next sync as long as the server retains change history. If change history has expired (`cannotCalculateChanges`), the plugin refreshes your unread count and preview list silently without emitting false historical alerts.

### Opening mail

Two settings control external handoff:

- **Mail app or webmail URL** (`open_command`) opens your mailbox from the panel header and acts as the fallback when clicking a message.
- **Message open command** (`open_message_command`, advanced) opens an individual message from a panel row or single-email notification. Use `{id}` where the validated JMAP email ID (ASCII letters, digits, `_`, `-`) should be substituted.

Standalone `https://` URLs are passed to `xdg-open`. Commands are split and executed directly without a shell, so pipes, redirects, `~`, and `$VARIABLES` are not expanded; quote arguments containing spaces. Non-HTTPS URL schemes, malformed URLs, and `{id}` in the executable or URL authority are rejected. Placing `{id}` in `open_command` hides the panel header **Open mail** button because the Inbox itself has no message ID.

| Pattern | `open_command` | `open_message_command` (optional) |
| --- | --- | --- |
| Webmail inbox | `https://app.fastmail.com/mail/Inbox/` | *(empty)* |
| Webmail with JMAP message links | `https://webmail.example.com/mail/folder/inbox` | `https://webmail.example.com/mail/message/{id}` |
| GUI mail app | `thunderbird` (or `geary`, `evolution`, `kmail`) | *(empty)* |
| Terminal mail app | `xdg-terminal-exec -- aerc` (or `ghostty -e aerc`) | *(empty)* |
| Custom opener CLI | `mail-opener` | `mail-opener -- {id}` |

## Settings

Open settings via the gear icon in **Settings → Plugins**, or run:

```sh
noctalia msg settings-open-plugin jungbl33/jmap-mail-notifier
```

| Setting | Key | Default | Description |
| --- | --- | --- | --- |
| JMAP session URL | `session_url` | *(empty)* | Required. Direct `https://` JMAP session endpoint. |
| Authentication | `auth_mode` | `bearer` | `bearer` (`Authorization: Bearer`) or `basic` (HTTP Basic). |
| Username | `username` | *(empty)* | Account username or email address. Shown and required only for `basic`. |
| API token / password | `api_token` | *(empty)* | Secret field for your API token or HTTP Basic password. Ignored when `token_file` is set. |
| Account label | `account_label` | *(empty)* | Optional display name for the tooltip, panel header, and summary alerts. Defaults to the JMAP account name, falling back to `username`. |
| Mail app or webmail URL | `open_command` | *(empty)* | External mail app command or `https://` URL for the panel header button and default click action. |

### Advanced settings

Shown when the **Advanced** toggle is enabled in Settings:

| Setting | Key | Default | Description |
| --- | --- | --- | --- |
| Token file | `token_file` | *(empty)* | Path to a file whose first non-blank line is the token or password (later lines, such as `pass` metadata, are ignored). Supports `~`. If unreadable or blank, sync retries without falling back to `api_token`. Reloaded automatically after HTTP 401 or a sync/SSE 403. |
| Fallback sync interval (seconds) | `poll_fallback_seconds` | `300` | Periodic sync interval (`30`–`3600`). Runs both as a safety check alongside SSE push and as the main sync timer if the server does not support SSE (`404`/`405`/`501` or omitted `eventSourceUrl`). |
| Max notifications per sync | `max_notifications_per_sync` | `25` | Cap per sync (`1`–`100`), including any overflow summary. For example, with `25`, 30 new messages produce 24 individual notifications and one summary for the remaining 6. |
| Message open command | `open_message_command` | *(empty)* | Command or `https://` deep-link template (supporting `{id}`) used for panel rows and single-email notifications. Falls back to `open_command` when blank. |

### Configuration file

You can also configure these keys in `~/.config/noctalia/config.toml` (changes saved in Noctalia's Settings window take precedence over `config.toml`):

```toml
[plugin_settings."jungbl33/jmap-mail-notifier"]
session_url = "https://mail.example.com/jmap/session"
token_file = "~/.config/jmap-token"
open_command = "https://webmail.example.com/"
```

## IPC

Trigger an immediate sync from a keybind or script:

```sh
noctalia msg plugin jungbl33/jmap-mail-notifier:jmap-notify all sync
```

`refresh` is an alias for `sync`. Always pass `all` as the target because the background service is not bound to a single monitor. The command has no effect before setup is complete or while Noctalia is in Offline Mode or suspended.

## Notes

- Only the Inbox of your JMAP session's primary mail account is monitored. Mail filed directly into other mailboxes is ignored; mail moved into the Inbox later updates the unread count without firing a new-mail alert.
- System suspend and Noctalia's Offline Mode (`shell.offline_mode`) pause SSE, polling, and **Mark as read** while keeping the last known unread count visible, then run a catch-up sync upon resuming or reconnecting.

### Privacy and security

- **Minimal data fetched:** Requests only sender, subject, short preview (up to 256 characters), timestamp, mailbox IDs, and keywords — never full message bodies or attachments. The only server mutation is setting `$seen` when you explicitly click **Mark as read**.
- **Network scope:** Connects only over HTTPS to your configured `session_url` and the HTTPS `apiUrl` (and optional `eventSourceUrl`) returned by that session. Trust your session endpoint, as returned API/event URLs may point to other HTTPS hosts.
- **Credential storage:** A secret entered in **API token / password** is stored unencrypted in Noctalia's state settings (`~/.local/state/noctalia/settings.toml`) and is included by `noctalia config export` unless you pass `--credentials omit`. Prefer **Token file** for a read-only secret file managed outside Noctalia settings.
- **Local state:** Sync state is stored in `~/.local/state/noctalia/plugins/data/jungbl33/jmap-mail-notifier/state.json`. It records only the session host/port, account ID, Inbox mailbox ID, last synced `Email` state cursor, and up to 500 notified message IDs — never URL paths/queries, credentials, or message text.
- **Removal:** Settings and `state.json` remain on disk if you disable or remove the plugin. Clear **API token / password** first if you want to erase a stored secret.
- **Spawned processes:** None by default. External commands run only when you configure `open_command` or `open_message_command` and click an item.

### Troubleshooting

Hover over the bar widget or open the panel to see the current error. Failed syncs retry automatically with backoff up to two minutes; right-click the widget to retry immediately.

| Message | What to check |
| --- | --- |
| `network error after …` | Server reachability and that its TLS certificate is trusted by your system. If each attempt fails after about `30.0s` following suspend, Noctalia is reusing a connection that died during sleep; syncing recovers on its own within about six minutes (a manual retry restarts that wait), or right away if you restart Noctalia. |
| `Server redirected` | Replace `/.well-known/jmap` with the final `https://` session endpoint (see **Session URL** above). |
| `Authentication rejected` | Token or app password validity and that **Authentication** (`bearer` vs `basic`) matches your server. |
| `token file unavailable` | File exists, is readable by your user, and has a non-blank first line. |
| `Read-only credentials` | Expected for read-only tokens; grant mail write access only if you want **Mark as read**. |
