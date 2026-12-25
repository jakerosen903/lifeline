# Deleting a recording

Principles 1, 7, 8 and 9 give the person control over the recording and protect other tellings.

## What the person chooses

Offer Delete recording from the detail of a completed session and at Finish. Show its date, available duration, affected transcript and memory counts and what survives. Explain that earlier exports and shared copies are separate. Cancel leaves the archive alone. Deleting a memory from Timeline still keeps the recording.

## Consistency

Stop playback and cancel pending processing. Check the selected session and its dependencies again in the write transaction. Refuse a changed selection or a staged restore. Reconcile surviving tellings in their original order, keeping deliberate corrections and privacy settings. Delete only photos with no owner left.

Commit the row changes together with relative filenames awaiting cleanup. A rollback leaves the files intact. Remove unowned files after commit. An absent file is already clean. On failure, show Deletion pending and retry on launch. Do not include pending media in a new export. Serialize the operation with backup and restore and compact new archive snapshots so deleted rows do not survive in unused database pages.

## Device test after the local recording beta

1. Keep a test backup outside the app. Record two fictional stories and finish both. Open the older one in Sessions and cancel deletion. Verify both play.
2. Start playback, delete the older story, then relaunch. Only the newer recording should remain and it should still play. Repeat from Finish and with a hidden recording.
3. Try a photo story attached to a person's page. Confirm the photo is still on that page. For a memory told twice, check the surviving telling and search for the removed phrase.
4. Export a fresh copy and restore it into a clean test installation. Verify the deleted recording stays gone and the surviving one still plays. Existing exports remain unchanged.
