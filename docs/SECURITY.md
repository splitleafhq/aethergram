# Security

## Reporting a vulnerability

Report it privately through GitHub's [private vulnerability
reporting](https://github.com/splitleafhq/aethergram/security/advisories/new), which opens a
draft advisory visible only to you and the maintainer. Do not describe it in a public issue.

If that link does not open a draft advisory, open a public issue saying only that you need a
private channel, without describing what you found.

This is a solo project. It offers no response-time commitment, because it could not keep one.

## What the consent gate covers

Consent is the trust boundary and it is checked before anything happens. Until the host calls
`updateConsent(.granted)`, `record` enqueues nothing, writes nothing to disk, resolves no
identifier, advances no counter, and reaches no transport. Withdrawing consent through a recorder
erases that recorder's queue file, its retention record, and its pending batch. A decline made in
another process — a containing app answering for its extension — takes effect when this process's
recorder is told; ADOPTING.md says how a host carries it across.

A request already handed to the transport when a decline lands is not recalled. The decline
cancels it, and a transport that honours cancellation, as the supplied adapter does through
`URLSession`, stops it; what the server had already received stays received. Nothing recorded
after the decline can join that request.

Erasing is best effort against a filesystem that can refuse it, and that is the one place the
promise is narrower than it sounds. If the queue file can be neither deleted nor overwritten, the
bytes stay where they are, and what is still guaranteed depends on how far the refusal went. The
store that was told to erase refuses to read that file for as long as it lives, so nothing goes
out through it. A mark written beside the file carries that refusal into later processes. Where
even the mark is refused — one set of permissions can stop all three — the refusal ends with the
process that made it, and a later one can read a file it was never told about.

So: bytes outliving a delete the filesystem refused is that failure and not this one. Those bytes
restored or sent while the store that erased them is alive, or while a mark it managed to write is
standing, is a vulnerability.

A process killed while it writes the queue leaves a second copy beside the file, which nothing reads or
sends. The next write takes its place, and an erase removes it with the queue file. Releases to 3.0.0
left the place of that copy to the system. For an unsandboxed Mac process it was beside the queue file,
under a name an erase now recognizes and removes, unless the directory refuses to be listed. For a
sandboxed one, which every iOS app is, it was the system's temporary directory: no erase looks there,
and iOS may clear it while the app is not running.

In scope is anything that gets data past that gate: a path that enqueues before the check, a
provider closure invoked while the answer is withheld, a queue file that survives a decline, a
counter that a host's data reset cannot reach, or a grant that resurrects signals recorded under
a previous decline.

Also in scope is the wire: a request built with a field the host did not supply, a payload that
carries more than the caller passed, or an adapter that persists anything at all. Adapters own the
wire and nothing else, so anything an adapter writes to disk is a bug in this model.

## What the package does not cover

The package does not decide what a signal means. Names, parameter keys, and values are the host's,
and a host that puts a user's name in a parameter has published a user's name. The adapter changes or
leaves out what its vendor would refuse, such as a character in a name, but nothing here looks at what
a name or a value says, and a report that this package transmitted what a caller handed it is not a
vulnerability.

Nor is the identifier the package's. `clientUserProvider` is the host's, called only on a transmit
consent already permits; how it is derived, whether it is stable, and whether it is reversible are
the host's decisions and the host's disclosure.

The queue file is a normal file in a directory the host chose. It has the permissions that
directory has, and an attacker who can write there can write to the whole container. No file
layout changes that, and reports resting on that access are not vulnerabilities in this model.

The vendor `appID` is public by that vendor's convention, and it and the `namespace` ship in every
binary. Finding either in a binary is expected.
