# Security

## Reporting a problem

Please use GitHub's private report: the **Security** tab of this repository,
then **Report a vulnerability**. Do not put a password, a host name, an
address or a recording of your own screen into a report.

## What to know before you use a client

- **Ordinary VNC is not encrypted.** `PlusRFB` speaks the VNC protocol as
  servers offer it. The picture, the clipboard and every key travel in the
  clear, and the VNC password login is weak by design. Use it on a network
  you trust, inside a VPN or through an SSH tunnel.
- **The account login of a Mac (type 30)** hides the name and password on the
  way, but it does not prove which computer answered, and the session after it
  is not encrypted.
- **Everything a host sends is treated as hostile.** Sizes, counts and
  compressed data are bounded before memory is set aside for them, and the
  parsers are run with damaged recordings in every test run.
- Passwords are kept in memory that is wiped after use. The package writes no
  log, stores nothing and connects to nothing but the host it is given.
