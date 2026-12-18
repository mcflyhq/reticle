# Reporting a security issue

Email [hello@baconlabs.xyz](mailto:hello@baconlabs.xyz) with the Reticle version, macOS version and a brief description of the impact. Use a test window with invented data to explain what happened. We can arrange a private follow-up if the details are sensitive.

Keep reports out of public issues. Leave out passwords, tokens, diagnostics containing home paths, raw pin stores, customer data and unredacted screenshots.

## What a pin can reveal

The target may include visible text, an app or window name, a browser URL, accessibility information and a cropped image. Review the Markdown and screenshots before sharing. Grant access only to agents you trust. A connected agent can request pins and screenshots through MCP and may send them to its provider.

## Working locally

Use the sample watcher’s default temporary store to try the protocol. The optional development store can contain real pins. The regular Mac download has its own store.

Get signed releases from [usereticle.app](https://usereticle.app/). Local builds use a development identifier and ad hoc signing. Keep macOS security checks enabled.
