# Finding a recording

People can find a recording even when they never kept a memory. Principles 1, 5, 7 and 9 apply.

## Two search scopes

Library opens first and keeps its existing names and memories. Switch to Recordings with the same query. An empty query shows eligible finished recordings by date, newest first, including audio without words. Each result gives the recording date and time. A text match adds a short excerpt and the start time of its segment.

Match word prefixes using the library's folding rules. All terms must occur in one visible segment. Prefer an ordered phrase and show one result per recording. Tapping a result opens the original session. The player waits for Play and starts at the match when that time is within the available audio. Search does not start the microphone or play sound.

## Privacy and availability

Read locally off the main thread. Discard stale reads and check the selected result against current data before opening it. Never persist queries or add transcript excerpts to the library index.

Exclude hidden sessions and hidden subjects. Withhold segments linked to hidden or restricted memories and people, withheld candidates and disclosure flags, along with overlapping segments. Exclude a recording when a disclosure in the session log has no safe boundaries, or when its only segments are protected. An AI exclusion alone allows local lookup. Opening a visible result leads to the same full detail and original audio available from Sessions. These filters govern discovery and do not redact the recording.

## Device checks

1. Record a fictional story with a distinctive phrase near the end. Keep no cards. Find the phrase under Recordings, open the result and verify silence until Play. Check the ending, go back and verify the query remains.
2. Record without a transcript. Clear the search, find the recording by date and play it. Cancel deletion, then delete it and check both search and Sessions after relaunch.
3. Hide a separate story and confirm it stays out of both recording searches and date browsing. Check that the original is still in Sessions.
4. Repeat the search with large text and VoiceOver. Check the date, time, excerpt and playback position. Test typing and clearing a query against a large disposable archive.
