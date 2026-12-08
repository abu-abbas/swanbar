# VPN Diagnostics acceptance checks

Use a Mac with the bundled engine and a designated test VPN. Use only
HTTPS endpoints you are authorized to test. The upload endpoint must accept
a PUT of a generated 1 MiB file. Use a disposable route and destination for
the test, and remove the uploaded fixture when finished.

- [ ] Open Diagnostics while connected and disconnected. Confirm opening the window starts no checks.
- [ ] Run connectivity checks with an inactive VPN, a working VPN, and a gateway that filters ICMP. Confirm loss, latency and jitter reflect responses and that filtered ICMP is reported separately from HTTPS reachability.
- [ ] Verify split DNS with a configured internal hostname. Check a TCP refusal, a TLS validation failure, and a working HTTPS response. Confirm the report names the observed outcome.
- [ ] Run download and explicitly authorize upload. Verify the byte/time bounds, cancel an in-progress transfer, and confirm the report labels the IPsec route as unverified.
- [ ] Close the window or change VPN state during a run. Confirm the run cancels and no late result appears.
- [ ] Inspect and clear local history. Copy and export text, Markdown and JSON. Verify exported reports omit profile names, credentials, hostnames, addresses and local paths.
- [ ] Verify the popover, profile selection and Software Update link in Light and Dark appearances. Check that the update link appears after an authenticated, compatible update check and opens the update section.
- [ ] Repeat the [icon migration checks](icon-migration-uat.md) using v1.1.0 as the predecessor when testing a production OTA upgrade.

## Throughput results and endpoint field (issue #21)

Run on a physical Mac connected to the VPN, with endpoints you are authorized to test. Download mode, 12 s, 8 MiB unless noted.

- [ ] Small JSON API that answers 200 (the endpoint from issue #21 if you authorize it): the result reads "Transfer complete (HTTP 200)", shows the rate and payload in bytes or KiB, Sample reads "Too small to estimate capacity (under 64 KiB)", and the footer says the sample is too small. History lists the rate with "(small sample)".
- [ ] Media endpoint that answers 206 (the JPEG from issue #21 if you authorize it): rate comparable to terminal curl, HTTP status 206, payload in KiB, Sample reads low confidence when under 1 MiB or 1 s.
- [ ] An endpoint that answers 401, 403 or 404: the result names the status, HTTP status and curl exit code 22 appear, no rate is shown and History lists "HTTP 403" (or the status seen).
- [ ] An endpoint that redirects (for example the http-to-https or trailing-slash form of a URL): the result says redirects aren't followed.
- [ ] Disconnect the VPN and test an internal-only endpoint: DNS or connect failure is named instead of "No qualitative result".
- [ ] Cancel a transfer in progress: no result is saved and the footer says diagnostics were cancelled.
- [ ] Throughput and Connectivity: the endpoint label sits on its own line above a full-width field. Paste a URL over 150 characters: the field scrolls, the label stays readable, nothing is clipped. Check Light and Dark, resize the window's height, and confirm its width stays fixed.
- [ ] An invalid entry (http, a query, a fragment or a user name) shows the one-line hint under the field and keeps the test button disabled.
- [ ] Copy Redacted Report and Export: they include HTTP status, curl exit code and Sample lines, and still omit the URL, host, profile name and any response text. Reports saved by v1.3.3 still open in History.
