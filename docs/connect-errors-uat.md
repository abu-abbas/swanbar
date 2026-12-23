# Connect error messages: physical Mac UAT (issue #24)

CI covers the log classifier with unit tests. These checks need a real Mac and gateway.

1. **Gateway assigns no IP.** Reproduce the issue #24 failure if it happens again (login works, no address). The popover banner shows one sentence starting "Signed in, but the gateway didn't assign an IP address." and an **Error Details…** button. The popover keeps its normal height and **Quit** stays visible.
2. **Error Details.** The sheet shows the full engine log, scrollable and selectable. The username, Local ID and gateway read `<username>`, `<local-id>` and `<gateway>`. **Copy Log** copies that text; **Show in Finder** selects a `connect-failure-*.log` file in `~/Library/Logs/SwanBar`.
3. **Wrong password.** Set a wrong XAuth password and connect. The banner says the gateway rejected the username or password.
4. **Wrong gateway.** Point a test profile at an address that drops IKE (for example a documentation address) and connect. The banner says the gateway didn't answer.
5. **Short errors.** Connect while another session is active: the helper's own sentence is shown as before, with no Error Details button.
6. **Diagnostics captures.** After several failed connects, earlier `diagnostic-*.log` captures in `~/Library/Logs/SwanBar` are still there.
