# REAPER Song Scheduler

A REAPER script for multi-act concerts and festivals. It reads the running order from an Excel song list, finds each act's playback tracks ("worktracks") in a folder tree, and lays them out on one `SONG` track in 10-minute slots, with a marker at the start of every song and a colored marker for every act. Lighting and video programmers can then time-code or rehearse against a single timeline that follows the show order.

![Preview of a two-day sample song list in the scheduler window](docs/images/scheduler-preview.png)

The screenshot shows the script running in REAPER 7.43 on a sample project: eight songs from four invented acts across two days, including a combined worktrack, a row flagged for review, a missing file and an ambiguous match.

## Requirements

- Windows, REAPER 7.43 or newer
- [ReaImGui](https://forum.cockos.com/showthread.php?t=250419) 0.10, installed through ReaPack
- Windows PowerShell 5.1 or newer (the Excel reader is a PowerShell script, so no Excel install is needed)
- A saved REAPER project with exactly one track named `SONG`

SWS and js_ReaScriptAPI aren't needed.

## Install

Copy these files into one folder, for example `<REAPER resource path>\Scripts\Reaper-song-scheduler`:

- `Reaper-song-scheduler.lua`
- `song_scheduler_core.lua`
- `song_scheduler_manifest.lua`
- `song_scheduler_reaper.lua`
- `song_scheduler_ui_helpers.lua`
- `excel_manifest.ps1`
- `worktrack_overrides.tsv`

Then load `Reaper-song-scheduler.lua` with Actions > Show action list > New action > Load ReaScript.

## Input format

The project folder is searched for the inputs, and both paths can be edited in the window:

```text
show-directory/
  show-project.rpp
  song-list/
    any-name.xlsx
  worktracks/
    DAY ONE/
      1-1. Artist A/
        01. Opening.wav
        02. Song A + Song B.wav
    DAY TWO/
      2-1. Artist C/
        01. Sunrise.wav
```

The workbook has a fixed layout: a sheet named `歌單整理` with a header row whose columns are, in order, artist, artist (English), performance number (`D1-1`), song number (`S01`), song title, song title (English) and worktrack status. Rows above the header are ignored. Performance numbers start with `D1` or `D2`, so the script handles a one- or two-day event.

Worktrack folders are matched to performances by their `1-1.` / `2-3.` prefix, and files are matched to songs by their leading number, falling back to the song title. Version words such as `live`, `mmo`, `kala` or `v2` and durations such as `(03_20)` are ignored when comparing titles.

## Workflow

1. Open the project and run the script.
2. Check the detected workbook and worktrack folder.
3. Click Refresh Excel and audio, then read through the preview and the status counts.
4. Click Rebuild all, or Append new rows if only new songs were added at the end of the list.
5. Check the result in REAPER and save the project yourself.

Rebuild all removes every media item on `SONG` and the markers the script created, then lays out the whole list from 00:00:00.

![The SONG track after Rebuild all on the sample list: one 10-minute slot per song, song markers (S01, S02+S03) colored by act, and a MISSING marker holding an empty slot](docs/images/timeline.png)
 Append new rows only works when the songs already in the project are an unchanged prefix of the current list; any edit, reorder or status change earlier in the list needs a rebuild.

## Scheduling rules

- Every item starts on a 10-minute boundary. Media longer than 10 minutes takes `ceil(duration / 10 min)` slots.
- Each song gets one marker at its start, named from the song number (`S01`). The first song of an act also gets a white marker with the act name.
- A worktrack that covers two consecutive songs becomes one item with a combined marker such as `S02+S03`.
- Acts alternate red and green on day 1 and blue and yellow on day 2. Day 2 continues after the last day 1 slot.

## Match statuses

| Status | Meaning |
|---|---|
| `MATCHED` | One worktrack was found. |
| `COMBINED` | One worktrack covers several consecutive songs. |
| `WARNING` | A worktrack was found, but the song list has a review note for it. |
| `MISSING` | No worktrack was found, or the song list marks it as missing. |
| `AMBIGUOUS` | More than one file fits; the script leaves it for you to resolve. |
| `UNREADABLE` | REAPER could not open the file. |

`MISSING`, `AMBIGUOUS` and `UNREADABLE` rows get a status marker and an empty 10-minute slot, so the rest of the timeline doesn't shift when the file turns up later.

For cases the matcher gets wrong, add a row to `worktrack_overrides.tsv` with the schedule key and a path relative to the worktrack folder:

```text
key	path
D2-3|S04	DAY TWO\2-3. Example Artist\04. Example Song (live edit).wav
```

## Safety

- Refresh only reads files; it never changes the project.
- A successful apply is a single undo step. If an apply fails partway, the script tries to roll back the changes from that batch only.
- The script never saves the project. Errors are shown in the window and in the REAPER console.

## Tests

The Lua tests run outside REAPER under [Fengari](https://fengari.io/) with a stubbed REAPER API. The converter test builds a small workbook and folder tree in the temp directory and runs `excel_manifest.ps1` on it.

```powershell
npm install
npm test
npm run test:converter
```

## Limitations

- Windows only, because the Excel reader is a PowerShell script.
- The sheet name, column headers and status phrases are fixed Traditional Chinese strings. Other layouts need changes in `excel_manifest.ps1`.
- Two days at most (`D1`, `D2`).

## License

MIT. See [LICENSE](LICENSE).
