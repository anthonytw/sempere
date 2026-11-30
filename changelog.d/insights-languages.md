### Fixed

- Note Insights: devices in different languages (an iPhone in Spanish, a Mac in English) now share the work by what each
  Apple Intelligence model can write: a device whose model lacks a note's language leaves it to one that has it, says so
  on the Insights screen, and no longer counts it as a failure. A note another device has already summarized is not reported as left
  undone, and a summary made under a newer OS is no longer shown as made with an older model.
- Note Insights: the switch in Settings always says why it cannot be changed (locked, read-only, removed from the vault),
  and a settings file this device cannot read is named on the Insights screen instead of showing the switch off. (Syncing
  the `insights/` folder still skips a run while that file is unreadable, without a message; nothing is lost.)
