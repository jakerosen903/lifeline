# Local recording beta

The first useful result is a recording the person can play again. Principles 1, 5, 7 and 9 apply.

## Recording

Start the microphone independently of on-device transcription. Show preparation until the first successful file write. If transcription starts late, keep the original timestamps. A failed transcription must leave capture running. Keep interrupted recordings recoverable. A failed audio write must leave the recording state.

When the person taps Finish, replace the recording controls with a saving indicator while the app closes the audio file and finishes any available transcript. Finish must offer the full original file, including the ending, without requiring words or suggestions. The Sessions list must reopen it. Handle missing or unreadable audio explicitly. Stop playback before capture.

## Processing

The December 26 update adds optional memory suggestions. Keep recording and transcription on the iPhone. Under **You → Settings → Story processing**, use a secure field to save or replace an Anthropic API key in Keychain. Removing the key turns off automatic processing. A saved key alone grants no permission.

- **Use AI for new recordings** defaults to off. When on, start extraction only after saving a new recording. Show a separate progress indicator while finding moments. Keep playback and Done available. On failure, explain that the recording is saved and where to retry.
- **Process skipped recordings** shows the eligible count and asks before sending those transcripts. This one-time action works with the switch off. Recheck eligibility before sending. Leave unfinished segments available for manual retry. Never resume processing automatically on launch, upgrade or restore.
- Send one eligible transcript segment at a time to Anthropic. Skip unfinished or hidden recordings, blank segments, material excluded from AI and segments already processed. Leave audio, photos, profile data and other stories out of each request. Stopping processing prevents further requests but cannot recall text already sent.

Keep on-device voice, prompts and fixed responses. Do not enable the remote interviewer, an automatic backlog worker or a duplicate pass. Scripted UI tests use local substitutes. The CLI remains separate.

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

### Optional AI checks

- [ ] Start with AI off and a saved test key. Finish a fictional story. Check that the original plays and no AI request starts. Enable AI and check that the earlier story still waits. Finish another story and check that playback and Done work while suggestions load.
- [ ] Turn the switch off. Check that the skipped count omits hidden recordings, excluded material and recordings without transcripts. Cancel the confirmation and verify nothing starts. Tap **Process skipped recordings** again and confirm. Check that the switch stays off and finished work leaves the count.
- [ ] With an eligible test transcript, go offline and request processing. Check that the failure leaves playback available. Reopen the app online and verify no automatic retry. Use **Process skipped recordings** to retry. Stop a batch midway and verify that only unfinished work remains eligible.
