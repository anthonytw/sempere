### Fixed

- Note Insights: Process Now no longer stops when a batch of notes fails (for example, the model's safety filter refusing
  lecture notes). It goes on through every remaining note and reports the failures at the end.
- Note Insights: Settings lists the notes that could not be summarized, with the reason, and a Try Again button for one note or
  all. A note the model refuses, or that is too long for it, is not asked again until its text changes.
