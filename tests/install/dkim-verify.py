"""Checks the DKIM signature of the message on stdin as a receiving mail server would, but with a given
DNS record. Usage: dkim-verify.py DOMAIN SELECTOR RECORD < message. Exits 1 and says why if it is not valid.
"""

import sys

import dkim

domain, selector, record = sys.argv[1:]
expected = f"{selector}._domainkey.{domain}"
asked = []


def lookup(name, timeout=5):
    """Stands in for DNS: knows only the expected record."""
    asked.append(name.decode().rstrip("."))
    return record.encode() if asked[-1] == expected else None


try:
    valid, reason = dkim.verify(sys.stdin.buffer.read(), dnsfunc=lookup), ""
except dkim.DKIMException as error:
    valid, reason = False, f" ({error})"

if not asked:
    sys.exit(f"the message has no usable DKIM signature{reason}")
if asked != [expected]:
    sys.exit(f"the message is signed with {', '.join(asked)}, not with {expected}")
if not valid:
    sys.exit(f"the DKIM signature does not match the record of {expected}{reason}")
