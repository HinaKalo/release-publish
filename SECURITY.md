# Security policy

Please report vulnerabilities privately through GitHub's
[private vulnerability reporting](../../security/advisories/new) for this repository,
not in public issues. Include the version (`relhub version`), what you did and what happened.

Scope that matters most: anything that lets a client install a package the server's
key did not sign, lets a caller publish without a valid token, or reads the signing key,
tokens or admin password hash.
