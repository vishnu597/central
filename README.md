# Central

A fast, keyboard-first macOS email client for Gmail and Outlook, written in Swift.

See [`mac/README.md`](mac/README.md) for building, running and package layout.

## Bring your own OAuth client

No OAuth credentials ship with this repository. To sign in to real accounts, register your own
public clients and pass their IDs to the app (Info.plist keys, `defaults write`, or launch
arguments). The keys are `CentralGoogleClientID` and `CentralMicrosoftClientID`; see
[`mac/README.md`](mac/README.md#oauth-configuration) for the required scopes and redirect URIs.
To try the app without accounts, launch it with `-CentralMockData YES`.

## License

MIT. See [LICENSE](LICENSE). Bundled Geist fonts are under the SIL Open Font License; see
[`mac/THIRD_PARTY_NOTICES.md`](mac/THIRD_PARTY_NOTICES.md).
