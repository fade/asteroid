# Recorded Icecast statistics responses

These unedited response bodies were recorded on 31 December 2026 from
Icecast 2.4.4 (Debian 2.4.4-4+b2, amd64), bound only to loopback.
`provenance.json` records the package digest, capture time, HTTP status, content
type, and SHA-256 digest of each body.
The Git attributes preserve payload bytes, including the 401 body's CRLF ending.

| Body | HTTP status | Current listener connections |
| --- | --- | --- |
| `zero.xml` | 200 | 0, with no sources |
| `mounted-zero.xml` | 200 | 0, with two sources |
| `multi-mount.xml` | 200 | 3 total: 2 curated and 1 shuffle |
| `unavailable.html` | 401 | Unavailable, not zero |

The sources used ffmpeg-generated non-musical silence. No audio is stored here,
and no production station, production credential, or listener identity was
used. The unavailable response used an invalid ephemeral test password.
These files contain operational response data, not an Icecast source-code or
recording extract. The repository licence does not purport to relicense
Icecast itself.

Malformed XML, unusual element ordering, and text-title examples in the Lisp
tests are separately labelled synthetic. Generated application HTML and
JavaScript are application output, not additional Icecast captures.
