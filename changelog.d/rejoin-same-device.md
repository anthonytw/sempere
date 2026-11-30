### Fixed

- Devices: a device that deleted a vault and joined it again no longer appears twice in home's device list. Deleting
  a vault from a device tells home (a signed notice, sent while a sync target is reachable); home's list marks the
  device as left, and approving the new join removes the old entry. A same-named entry that did not leave is replaced
  only when you choose to in Add Device.
