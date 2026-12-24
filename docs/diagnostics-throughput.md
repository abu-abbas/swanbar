# Throughput results (issue #21)

The Throughput page runs one bounded HTTPS transfer that the user confirms, with
`/usr/bin/curl`, a replaced environment (`LC_ALL=C` only) and these fixed options:
`--disable --globoff --silent --proto =https --noproxy * --connect-timeout 4
--output /dev/null --fail --max-time <4-20> --max-filesize <1-8 MiB>`, plus `--range`
for a download or a generated 1 MiB `PUT` for an upload. Redirects are not followed.
None of this changed.

## Why v1.3.3 said "No qualitative result"

v1.3.3 named only curl exit codes 6, 7, 28, 63 and the TLS codes. Every other nonzero
exit, and in particular **exit 22** (`--fail` stopping at an HTTP status of 400 or more),
fell through to "No qualitative result". It also read curl's write-out only on exit 0,
so the HTTP status that curl still printed was thrown away.

Reproduced with the exact production arguments against the loopback fixture
(`ci/diagnostics-https-fixture.py`):

| Fixture | curl exit | write-out `%{http_code} %{size_download}` | v1.3.3 showed |
|---|---|---|---|
| Small JSON, HTTP 200, ignores Range, 1,046 bytes | 0 | `200 1046` | measured (no failure) |
| Media honouring Range, 301,208 bytes | 0 | `206 301208` | measured |
| HTTP 401 / 403 / 404 / 416 / 429 / 500 | 22 | `401 0` … `500 0` | No qualitative result |
| Truncated body | 18 | `200 100` | No qualitative result |
| Redirect 302 | 0 | `302 0` | Endpoint did not complete the bounded transfer |
| Closed port / `.invalid` host / untrusted CA | 7 / 6 / 60 | `000 0` | named correctly |

So a small HTTP 200 JSON that ignores Range is **not** rejected by curl or by the old
success checks. The owner's failed run (0.1 s, "No qualitative result") therefore ended
with a nonzero curl exit that v1.3.3 did not name. The loopback tests reproduce that
class of error, not that historical request: exit 22 (an HTTP error status), 16, 18, 52,
56 or 92 would all have shown the same message, and a fast failure alone does not show
which. The exit code and status of that run were never recorded, so its cause remains
unattributed until a real run on this build records them.

## What changed

- The result keeps the request's outcome apart from the sample's quality: completed,
  HTTP failure (with its status), redirect rejected, timeout, DNS, connect, TLS, byte
  limit, curl stopped (with its exit code and curl's documented meaning when known),
  curl could not run, or unsupported limits. Cancellation still discards the run.
- The HTTP status and curl exit code are kept when known and never invented. A status
  of `000` (no response) is not kept. Exit 22 is reported as an HTTP failure only when
  curl recorded a 4xx or 5xx status; otherwise it stays "curl stopped with exit code 22.
  Reason unknown."
- Reports store `httpStatus`, `curlExitCode` and `sampleQuality`. All are optional, so
  history saved by earlier versions still decodes. Nothing from stderr, headers or the
  body is read, and the URL is still never stored.

## Sample quality thresholds

curl's rate is the payload divided by the whole request time, including DNS, TCP, TLS,
the request round trip and the server's own processing. A TCP connection starts with an
initial window of about 10 segments (about 14.6 KB) and roughly doubles each round trip,
so a transfer under 64 KiB finishes within the first few round trips and its rate is
mostly latency and server time.

The owner's own evidence on the same host shows the effect:

| Sample | Payload | Time | Rate |
|---|---|---|---|
| JSON API (terminal curl) | 1,046 bytes | 0.39 s | 0.021 Mbps |
| Site root (SwanBar) | about 55 KB | 0.6 s | 0.82 Mbps |
| JPEG (terminal curl) | 301,208 bytes | 0.55 s | 4.36 Mbps |

Rules (`SampleQuality`):

- **Insufficient** under 64 KiB: the rate is shown but labelled "Too small to estimate
  capacity".
- **Low confidence** under 1 MiB or under 1 s.
- **Adequate** from 1 MiB and 1 s.

These thresholds are heuristic quality labels chosen from TCP slow start and the
evidence above, not a validated estimate of tunnel capacity. They describe how much a
single transfer says. Even an adequate sample is a rate to one
endpoint, not the VPN's capacity, and the route it took is still unverified.

## Unrelated CI change

`ci/build-vpn-gateway.sh` pins `linux-virt` to the 6.18 series (`linux-virt~6.18`) and logs the
build it installed. Exact pins (6.18.66-r0, 6.18.67-r0, 6.18.70-r0) each stopped working when
Alpine 3.23 published a newer build, so the isolated VPN test gateway could not be built. This only affects the CI
gateway image, not the app, helper or engine.
