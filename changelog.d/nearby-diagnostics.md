### Added

- Joining nearby: "Copy Nearby Log" (and a share button) on the join and Add Device screens copies what the direct link did, with
  times, to send to the developer. It holds no notes, keys, words or vault secrets.

### Fixed

- Joining nearby: a connection that is still setting up the peer-to-peer link is given a few seconds to finish instead of being
  given up on at its first wait, and a device that connects again while its old session is still held on home takes that session
  over instead of being told "busy".
