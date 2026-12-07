# Security Policy

## Supported Versions

Security fixes go to the latest release. Please upgrade before reporting.

| Version | Supported |
|---------|-----------|
| Latest release | ✅ |
| Older releases | ❌ |

## What is sensitive here

`supabase_app_distribution` decides which APK an Android app installs, so a
flaw here can put someone else's code on users' devices. These are
vulnerabilities:

- **Installing an APK that was not published.** The app checks the SHA-256 of
  every download against the manifest before it opens the installer. A way
  around that check, or to make the app install a file other than the one it
  verified, is a vulnerability.
- **Publishing an APK signed with another key.** The publisher refuses an APK
  whose signing certificate differs from the one recorded in the published
  manifest, unless that is explicitly overridden. A way to slip past that
  signing lock without the override is a vulnerability.
- **Writing to the bucket without being a publisher.** Publishing can sign in
  as a publisher user, whose uploads are limited by the RLS policies in
  `supabase/app_distribution.sql`. A way for any other user, or for `anon`, to
  upload, overwrite or delete a release, or to read or change the publishers
  list, is a vulnerability. The service-role key bypasses RLS on the whole
  database: it belongs on a trusted machine only, never in an app or a
  repository, and its misuse is not a flaw in this package.

So is anything in how this repository builds and publishes the package.

## Reporting a Vulnerability

**Preferred:** GitHub's
[private vulnerability reporting](https://github.com/Franklyn-R-Silva/supabase_app_distribution/security/advisories/new)
("Report a vulnerability" under the Security tab).

**Or** email the maintainer at franklyn.dev.mobile@gmail.com. Either way, include:

- A description of the vulnerability and its impact
- Steps to reproduce (a minimal sample is ideal)
- The `supabase_app_distribution`, Flutter, Android and Supabase versions affected

Please do not open a public issue for a vulnerability.

## Response Expectations

- **Acknowledgement:** within 5 business days
- **Assessment & fix timeline:** communicated after triage
- **Disclosure:** coordinated. Reporters are credited unless they prefer to
  stay anonymous.
