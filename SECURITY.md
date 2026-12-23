# Security policy

## Reporting a vulnerability

Report security problems privately, through GitHub's private vulnerability
reporting: on this repository's **Security** tab, choose **Report a
vulnerability**, or go straight to
<https://github.com/wilderness-cloud/rules_elixir/security/advisories/new>.
Please don't open a public issue or pull request for one.

Include what you can of:

- the release or commit affected
- what an attacker could do, and under what conditions
- how to reproduce it: a minimal workspace, the command, and what it printed

The report stays private between you and the maintainers until a fix is out.
The advisory is where we discuss it, and you can follow it there.

## Supported versions

Fixes land on `main` and ship in the next release. Older releases don't get
backported fixes.

## Scope

rules_elixir runs code at build time: repository rules fetch and inspect Hex
and git packages, and actions compile, test and package them. Reports about
how it does that are in scope, for example a package checksum that isn't
checked, a fetch that can be redirected, or an action that reads or writes
outside its sandbox.

A vulnerability in a Hex package, OTP or Elixir themselves belongs to that
project. If rules_elixir pins or fetches a known-vulnerable version by
default, report that here.
