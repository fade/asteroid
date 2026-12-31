# Icecast administrative statistics

Set `ICECAST_ADMIN_PASSWORD` to the password configured on your Icecast server
before starting Asteroid. `ICECAST_ADMIN_USER` is optional and defaults to
`admin`. An explicitly empty username, a username containing a colon, and
credentials containing control characters are rejected.

There is no default administrative password. Existing local installations must
supply their configured password, too. Without it, Asteroid makes no admin
request: Now Playing shows `Unavailable`, the live Icecast status API returns
503, and the statistics poller does not store a fabricated zero. A fixed warning
identifies missing or invalid configuration without printing credentials.
Configure this before restarting a local station rather than relying on the
old source-code password.

Use a private environment file (mode 0600) or your service manager's environment
configuration. Do not commit it or put credentials in URLs or command arguments.
The cutover script preserves these two environment variables and accepts them
through its private `--env-file` input.

`ASTEROID_STREAM_URL`, or the stream URL derived from `STATION_URL`, selects the
Icecast base URL. All administrative paths use it:

| Caller | Resource |
| --- | --- |
| Now Playing and live Icecast status | `admin/stats.xml` |
| Background statistics | `admin/stats.xml` |
| Background client geography | `admin/listclients?mount=…` |

A reverse-proxy path prefix is preserved. HTTP is allowed only for the literal
hosts `localhost`, `127.0.0.1`, and `::1`. Other endpoints require HTTPS with
certificate verification. Requests do not follow redirects or use an HTTP proxy.
Point directly at the final protected endpoint; an HTTP redirect to HTTPS is
not a substitute. An unavailable or rejected response is not a zero count.

## Docker development setup

Export the same admin settings for the station process and Docker Compose.
Compose requires `ICECAST_ADMIN_PASSWORD`; startup fails explicitly when it is
missing. The Icecast entrypoint renders the admin settings into a private XML
configuration through the supplied POSIX shell renderer. Credential values are read from
the environment, not command arguments, and removed from the environment before
Icecast starts. XML metacharacters are escaped.

Both supplied Icecast XML files are templates, not ready-to-run configurations.
For a non-container local server, render the selected template with
`sh docker/configure-icecast.sh` into a private file before passing it to Icecast.
Do not run a template containing `__ICECAST_ADMIN_…__` markers directly.

The existing source and relay password settings are separate from this admin
contract. Configure them independently for a non-development deployment.
