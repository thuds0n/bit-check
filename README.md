# Bit Check

Bit Check is a native macOS application that looks for evidence that an audio file was transcoded or upconverted from a lower-quality source.

It inspects the encoded stream metadata separately from the file container, samples audio throughout the track, and analyses the decoded spectrum with native `AVFoundation` and `Accelerate` APIs. Processing stays on the Mac and does not require third-party tools or services.

The current detector is an experimental baseline. Its bitrate and confidence models are calibrated on encodes made with a few common encoders, so results for other files are less certain.

## Usage

Open `BitCheck.xcodeproj` in Xcode and run, or build from the command line:

```bash
xcodebuild -scheme BitCheck -destination 'platform=macOS' build | xcbeautify
```

**Requires macOS 14+.**

Once running:

- Drag audio files or folders onto the list, which shows a blue border when it will take them, or use **Add** in the toolbar, which takes both.
- Select **Analyse** to check every file that has no result yet, so adding to a finished list checks only the new files. To repeat a check, use **Analyse Selected** or **Analyse All Again**, under the arrow beside the button or in the **Analysis** menu. Bit Check processes a bounded number of files concurrently and shows progress; **Cancel** stops the batch and keeps every finished result, and also stops an import.
- Review the format, estimated source, verdict, and integrity of each file. Control-click the column headers to show the optional **Folder**, **Artist**, **Album**, **Cutoff** and **Confidence Score** columns.
- Full-stream technical checks are enabled by default and can be disabled in the same menu for a quicker spectral-only pass.
- Select a result to see its details in the inspector: the artwork and names that identify the file, what the verdict means, the estimated source and integrity findings. Music tags, file properties and the measurements behind the result open below, and stay open from file to file. Select several files to see how many have each verdict and integrity result; each counts once, under its most serious finding. Show or hide it with the info button in the toolbar or with ⌥⌘I.
- Double-click a result, or select it and press Space or click **Spectrogram** in the toolbar, to open its spectrogram. **Show in Finder** reveals every selected file.
- Search file names, folders, titles, artists and albums with ⌘F, or use the **Filter** menu. **Needs Review** shows every file with a likely transcode or re-encode, a bandwidth that looks lossy, a bitrate its audio does not support, a defect, a warning, or no clear answer. The status bar totals always cover the whole list.
- Press Delete to remove the selected files from the list. Removing files and **Clear List** can be undone until the next analysis starts, and never touch the files themselves.
- Copy the selected results with ⌘C and paste them into a spreadsheet, one line per file: path, format, estimated source, verdict, and integrity.
- Save the list as a CSV file with **Export Results…** in the **File** menu. See [Exporting Results](#exporting-results).

| Command | Shortcut |
|---|---|
| Add Files or Folders | ⌘O |
| Analyse / Analyse Selected | ⌘R / ⇧⌘R |
| Cancel | ⌘. |
| Export Results | ⇧⌘E |
| View Spectrogram | ⌘Y |
| Show in Finder | ⌥⌘R |
| Remove from List / Clear List | ⌫ / ⌥⌘⌫ |
| Find | ⌘F |
| Clear Search and Filters | ⌥⌘0 |
| Show or Hide Inspector | ⌥⌘I |

Supported formats: MP3, FLAC, WAV, AAC (M4A), AIFF, ALAC, OGG, Opus

### Reading the Results

**Verdict** is one of:

- **No lossy trace**: nothing points to an earlier lossy encode. High-bitrate lossy encodes can look identical, so this is not proof of a lossless origin.
- **Likely transcoded**: a lossless file whose audio carries a trace that only a lossy codec leaves.
- **Bandwidth looks lossy**: a lossless file whose audio stops abruptly, as it does after a lossy encode, but where no trace of a codec was found. Some genuine recordings end the same way, so compare another copy before replacing the file.
- **Likely re-encoded**: a lossy file that carries the block pattern of an earlier lossy encode, so it was very likely compressed at least twice.
- **Below stated bitrate**: a lossy file whose audio stops well below where its stated bitrate normally does. It may have been re-encoded from a lower bitrate, but an encoder or master with a low cutoff looks the same.
- **Lossy format**: a lossy file with neither sign. Some re-encodes leave none, so this does not rule one out.
- **Inconclusive**: the available signals did not agree strongly enough for the current model.
- **Defective**: the full-stream check found a defect, which replaces the verdict.

A file that is not finished shows its progress here instead, and one that could not be analysed says so.

**Estimated Source** shows a bitrate only when the verdict supports one, and a range where encoders treat several bitrates alike. **None found** means no lossy source was detected; **Unclear** means the evidence does not settle it, which is normal for high-bitrate files whose encoder removed nothing, and the inspector lists the closest match if there is one. **AAC · unclear** means an earlier AAC encode was found but not its bitrate.

**Integrity** shows the most serious finding from the full-stream check. **Clear** means every check ran and found nothing; **Not checked** means the checks were off or did not finish.

The confidence score, out of 100, is shown only when the verdict supports an estimate. It measures the strength of the estimate, not the chance that it is right, and is worked out differently for each kind of evidence.

The detected cutoff is kept separate from the estimated source bitrate. A premature, stable cutoff in a lossless container suggests an earlier lossy source but does not prove one; a spectrum extending towards Nyquist without a clear shelf supports a lossless interpretation.

Colour only repeats what the symbol and text already say: green for nothing found, orange for something to review, and red for a likely transcode or a defect.

### Music Tags

Bit Check shows the title, artist, album, album artist, track, disc, year, and front cover stored in each file. It reads them when a file is added, so remove a file and add it again to pick up later changes. It never writes to your files.

### Exporting Results

**Export Results…** saves the files the table currently shows, in its current order. A search or filter leaves the rest out, and the save panel says how many files will be saved; clear the search and filters to export the whole list. The command is available when no import or analysis is running.

Each file is one row: name, folder, format, codec, bitrate, sample rate, channels, duration, verdict, estimated source, how it compares with the stated bitrate, confidence score, integrity with the detail of its most serious finding, detected cutoff, and a short explanation.

- Files without a result are included, and **Verdict** says why: **Not analysed**, **Cancelled**, **Could not decode** or **No estimate**.
- The confidence score is filled in only where the verdict supports an estimate. As in the app, it is not a probability.
- The detected cutoff is left empty for **No lossy trace**, where it would only mark the natural edge of the recording.
- The file is UTF-8 and opens in Numbers and Excel. A name that begins with `=`, `+`, `-` or `@` gets a leading apostrophe, so a spreadsheet does not run it as a formula.

### Spectrogram Viewer

Each file opens in its own window, with time across, frequency upwards, and colour for level: the lighter, the louder, from −120 dBFS to 0 dBFS. For files with several channels it draws the first.

- **Linear** shows a cutoff most clearly; **Log** gives low frequencies more room. Bit Check remembers your choice.
- **Cutoff** marks the detected cutoff once the file has been analysed. It is unavailable when the verdict is **No lossy trace**.
- **Grid** extends the labelled axis marks across the plot. The shorter marks fall at round values between them: every 1 kHz on Linear for 44.1 to 96 kHz files at the usual window size.
- The axes always label the top frequency the file can hold and its exact length.
- Move the pointer over the plot to read the time, frequency, and level under it.

A transcoded file often shows a horizontal shelf where an earlier encoder removed high-frequency content. Naturally bandwidth-limited recordings can look similar, so the app combines this view with several other spectral measurements.

## Algorithm

See `METHODOLOGY.md` for the full specification.

Short version:

1. Read up to 30 seconds of decoded PCM from one region for short files or five distributed regions for long files.
2. Analyse every decoded channel with 8192-sample Hann windows and 50% overlap.
3. Average squared FFT magnitudes in the power domain using Welch's method.
4. Find the steep drops an encoder's low-pass leaves, in the loudest level each frequency reaches.
5. Retain per-window cutoff percentiles, bandwidth spread, shelf persistence, temporal/channel stability, high-band energy, spectral flatness, method agreement, and sample support.
6. Search for the block grid of an earlier MP3 or AAC encode.
7. Read the bitrate from low-pass positions measured for each codec or, in a lossless file, from the rounded numbers an earlier MP3 or AAC encode left. Give no estimate without either, and compare any estimate with the bitrate the file states.
8. When enabled, decode the complete stream in bounded chunks to detect read failures and measure duration shortfall, sample clipping, peak amplitude, and long silence.

See `METHODOLOGY.md` for the current formulas, cutoff tables, confidence model, and limitations.
