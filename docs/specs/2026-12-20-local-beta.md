# Local recording beta

The first useful result is a recording the person can play again. Principles 1, 5, 7 and 9 apply.

## Recording

Start the microphone independently of on-device transcription. Show preparation until the first successful file write. If transcription starts late, keep the original timestamps. A failed transcription must leave capture running. Keep interrupted recordings recoverable. A failed audio write must leave the recording state.

Finish must offer the full original file, including the ending, without requiring words or suggestions. The Sessions list must reopen it. Handle missing or unreadable audio explicitly. Stop playback before capture.

## Processing

This iOS build is local only. The live app must have no external interviewer, extractor, sorting worker or duplicate pass. A legacy key and pending rows grant no permission, including after restore. Settings can remove an old key. The CLI and scripted UI tests remain separate.

Store local transcript segments with a distinct status. Never queue them, include them in previous transcript context or count them as work left to do. Retain the on-device voice, prompts and fixed responses. Do not claim that an unavailable model checked a story.

Exclude hidden recordings from the everyday suggestion and unresolved name lists. Keep the original available in its own detail view. A comparison with a known year must ask which side the person means. An uncertain answer must leave dates alone.

## Backup

Only a completed export can advance Last export. Keep the previous receipt on cancel or failure. Clean up the temporary archive. A receipt belongs to this installation's archive. Do not migrate the older timestamp recorded before the user saved.

## Checks before distribution

Run the package tests and scripted iOS tests in the [setup guide](../../README.md#run-the-tests). The simulator uses generated audio and saves test copies straight to Documents. Use fictional stories and a disposable archive on an iPhone for the checks below.

- [ ] In airplane mode, start a story and say a distinctive opening as soon as Recording appears. Say a distinctive ending immediately before Finish. Play both ends from Finish and again from Sessions after relaunch.
- [ ] Try a language without an installed speech model. Confirm that audio continues, the prompt stays visible, and Finish offers playback without waiting for text. Try again after a model has installed.
- [ ] Cancel while the microphone is preparing. Verify that no empty session appears after relaunch. If any sound was already saved, check that it remains playable.
- [ ] Pause, take a phone call, then come back. A manual pause should hold until Resume. Repeat while recording and with a Bluetooth route change. Check that the recording label follows actual writes.
- [ ] Force quit after at least 15 seconds and reopen. Check that recovered audio is identified as partial. Try a failed write on a low-storage test phone. Lifeline must never claim the full file was saved after a failed write.
- [ ] Include a photo story and a hidden recording. In Settings, cancel a save to Files, then complete a save. Only the completed save should change Last export. Restore that copy on a **clean test installation**. Check playback, photo links and hidden status. The copy contains private material, including hidden stories.
- [ ] Repeat the main flow with VoiceOver and the largest text size. Check recording announcements, Pause, Finish, the player, the scrubber and the date choices.

Keep remote processing out of this beta. Any future service must require separate per-recording consent and enforce exclusions and revocation.
