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
