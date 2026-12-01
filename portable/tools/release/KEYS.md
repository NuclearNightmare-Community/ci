# Catalog signing keys (CAP-9)

The three minisign keys that sign the mod catalog. Their public keys are the verifier's only trust roots: `$BuiltInKeys` in `verify.ps1` (the manager carries the same three). This file is the record; `verify.ps1` stays the one place the keys live in code. Rules: `_bmad-output/specs/spec-distribution-v0/release-process.md` ("Keys (CAP-9)") and `index-format.md` ("Trust roots").

No private key, password or signature is ever kept in this repo, in `build/`, or anywhere an agent can read.

## Keys

| Role | Name | Public key | Key id | Created | Private key kept on | Signs |
|---|---|---|---|---|---|---|
| `release` | `release-2026` | `RWTMW3t2NIgJibv9elTEM/p2j9B2DrKzVoduupfCeEsSP0bWFXT5M8B3` | `CC5B7B7634880989` | 2026-10-28 | USB drive A, offline, password-protected | `index.json`, `keys.json` |
| `backup` | `backup-2026` | `RWQcDPnLk/l0BKY4ofTxhZvyEPjSOLs7llh1qJjaXY53fKaWT3yIuuxP` | `1C0CF9CB93F97404` | 2026-10-28 | USB drive B (separate media), offline, password-protected | the same, if the primary is lost |
| `revoke` | `revoke-2026` | `RWTUp/4U9P3jFC1b+ZSruRd583xJKN107RdGsdGO1wIBrBMRqxkuR5uX` | `D4A7FE14F4FDE314` | 2026-10-28 | removable media held by the maintainer, password-protected | `revoked.json` only |

Each key's password is kept separately from its media (for example in a password manager). A forgotten password is handled as a lost key (see "Rotation and loss").

The key id is bytes 2-9 of the decoded public key in file order, as `verify.ps1` prints it in `signer:` lines. minisign's own `.pub` comment shows the same bytes reversed; don't copy the id from there.

## Ceremony (done once)

1. **Disconnect this PC from the network** (unplug the cable, turn Wi-Fi off) and keep it off until the key media are unplugged again.
2. Plug in the removable media. The release and backup keys go on different volumes; the revoke key may share either. Create an empty folder for each key.
3. In your own terminal: `./tools/release/new-keys.ps1 -ReleaseDir <dir> -BackupDir <dir> -RevokeDir <dir>`. minisign asks for each key's password twice. The script refuses folders that aren't on removable media, are inside a git working tree, or already hold key files, and release and backup on one volume.
4. Unplug the media and store them apart. Hand back only `build/keys/public-keys.json`.
5. Copy the three keys verbatim into `$BuiltInKeys` and into the table above; `tools/release/tests/run-tests.ps1` checks the constant.

## Rehearsal (once, before the first public release)

Run with the key media plugged in, after the constant is filled and committed: `./tools/release/rehearse.ps1 -ReleaseKey <release.key> -BackupKey <backup.key> -RevokeKey <revoke.key>`. It signs throwaway files in a temp folder through `index.ps1` against the built-in keys only and deletes them.

Run by the maintainer on 2026-10-29: `rehearsal: passed`.

| | |
|---|---|
| Date | 2026-10-29 |
| minisign | minisign 0.12 |
| Verifier commit | `3aa24ae5f8d88249d98801bf75c04fc0f72bc307` |

| Case | Expected | Result |
|---|---|---|
| index signed with backup | `ok` | PASS (`ok`) |
| index signed with release | `ok` | PASS (`ok`) |
| revoked list signed with revoke | `ok` | PASS (`ok`) |
| revoked list signed with release | `unknown-key` | PASS (`unknown-key`) |
| revoked list signed with backup | `unknown-key` | PASS (`unknown-key`) |
| index signed with revoke | `unknown-key` | PASS (`unknown-key`) |

## Rotation and loss

- **Rotation:** release-process.md, "Keys (CAP-9)": sign a `keys.json` naming the next release key (`next_release`), publish it, keep signing with the old key until every supported manager version ships the new key, then switch and update `$BuiltInKeys` and this file.
- **Loss of the primary release key:** sign with the backup key (the verifier already trusts it), then rotate to a new primary as above.
- **Loss of the revoke key:** generate a new revoke key the same way, ship a manager build with it in `$BuiltInKeys`, and update this file. Until then no new revoked list can be published.
- **Loss of both release keys:** release-process.md: ship a manager build with new keys, plus manual reinstall instructions on the Nexus pages (the manual zip path stays supported for this).
